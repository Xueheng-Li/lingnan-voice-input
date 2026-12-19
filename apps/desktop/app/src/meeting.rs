//! Meetings never pass through the dictation insertion or clipboard pipeline.
use crate::{
    credentials,
    gui::{Face, Message, Tone},
    live::Ui,
};
use anyhow::{Context, Result, ensure};
use lingnan_core::{
    asr::Asr,
    audio::{self, RATE},
    config::Config,
    meeting::{
        LlmMinutesConfig, MeetingAudioMixer, MeetingOptions, MeetingRecording,
        export_meeting_markdown, generate_meeting_minutes, meetings_dir, transcribe_meeting_wav,
    },
};
use lingnan_platform::{capture::Mic, desktop::Fence, loopback::LoopbackCapture, tray::Meeting};
use std::{
    path::{Path, PathBuf},
    process::Stdio,
    sync::mpsc,
    time::{Duration, Instant, SystemTime},
};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};

const MIC: &str = "会议录音中（仅麦克风）";
const BOTH: &str = "会议录音中（系统声音+麦克风）";
const TRANSCRIBING: &str = "正在转写会议录音…";
const SUMMARIZING: &str = "正在生成会议纪要…";

struct Export {
    path: PathBuf,
    summary: bool,
    failed: usize,
    windows: usize,
}

async fn process(
    recording: MeetingRecording,
    cfg: &Config,
    asr: &Asr,
    progress: impl Fn(&'static str),
) -> Result<Export> {
    let settings = cfg.snapshot(false, false);
    progress(TRANSCRIBING);
    let started = Instant::now();
    let transcript = transcribe_meeting_wav(
        &recording.wav_path,
        asr,
        MeetingOptions {
            hotwords: settings.context(),
            ..Default::default()
        },
    )
    .await?;
    let failed = transcript
        .segments
        .iter()
        .filter(|s| s.failure.is_some())
        .count();
    let windows = transcript.segments.len();
    eprintln!(
        "会议转写 {} ms，失败 {failed}/{windows} 段",
        started.elapsed().as_millis()
    );
    let path = export_meeting_markdown(&recording, &transcript, None)?;
    let mut summary = false;
    if transcript.segments.iter().any(|s| !s.text.is_empty())
        && cfg.llm_configured()
        && let Some(key) = credentials::llm_key(cfg).await
    {
        let llm = LlmMinutesConfig {
            base_url: cfg.llm_base_url.clone(),
            model: cfg.llm_model.clone(),
            api_key: Some(key),
        };
        progress(SUMMARIZING);
        let started = Instant::now();
        if let Some(minutes) = generate_meeting_minutes(&transcript, Some(&llm)).await {
            eprintln!("会议纪要 {} ms", started.elapsed().as_millis());
            export_meeting_markdown(&recording, &transcript, Some(&minutes))?;
            summary = true;
        } else {
            eprintln!("会议纪要生成失败，已保留逐字稿");
        }
    }
    Ok(Export {
        path,
        summary,
        failed,
        windows,
    })
}

pub async fn file(wav: &Path, system: Option<&Path>, cfg: &Config) -> Result<()> {
    let asr = Asr::new(&cfg.asr_base_url, credentials::primary(cfg)?)?
        .configured(&cfg.asr_model, cfg.asr_context)?;
    let mic = audio::read_wav(wav)?;
    let track = system.map(audio::read_wav).transpose()?;
    let mut mixer = MeetingAudioMixer::new(SystemTime::now())?;
    for block in mic {
        mixer.push(&block?, None)?;
    }
    let recording = mixer.finish()?;
    if let Some(track) = track {
        let mut pcm = Vec::new();
        for block in track {
            pcm.extend(block?.into_iter().map(|v| (v * 32768.).round() as i16));
        }
        recording.mix_system(0, &pcm)?;
    }
    let result = process(recording, cfg, &asr, |msg| eprintln!("{msg}")).await?;
    println!("{}", result.path.display());
    ensure!(result.failed < result.windows, "会议转写失败，已保留录音");
    Ok(())
}

fn open(path: PathBuf) {
    #[cfg(windows)]
    let program = "explorer.exe";
    #[cfg(not(windows))]
    let program = "xdg-open";
    #[cfg(not(windows))]
    if std::env::var_os("DISPLAY").is_none() && std::env::var_os("WAYLAND_DISPLAY").is_none() {
        eprintln!("{}", path.display());
        return;
    }
    tokio::spawn(async move {
        let result = tokio::process::Command::new(program)
            .arg(&path)
            .env_remove("LLM_API_KEY")
            .env_remove("ASR_API_KEY")
            .env_remove("ASR_FALLBACK_API_KEY")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .await;
        if !result.is_ok_and(|s| s.success()) {
            eprintln!("请手动打开 {}", path.display());
        }
    });
}

pub fn open_folder() {
    if let Ok(path) = meetings_dir()
        && std::fs::create_dir_all(&path).is_ok()
    {
        open(path);
    } else {
        eprintln!("无法打开会议记录文件夹");
    }
}

enum Update {
    Recording(&'static str),
    Progress(&'static str),
    Done(Result<Export>),
}

#[derive(Default)]
pub struct Controller {
    updates: Option<UnboundedReceiver<Update>>,
    recording: bool,
}

fn show(ui: &Ui, face: Face, label: &str) {
    ui.status.send_replace(label.into());
    ui.show(Message::State(face));
}
pub fn failure(ui: &Ui, label: &str) {
    show(ui, Face::Terminal(Tone::Error, label.into()), label);
}

impl Controller {
    pub fn active(&self) -> bool {
        self.updates.is_some()
    }

    pub fn start(&mut self, ui: &Ui, mic: Fence, mut cfg: Config, asr: Asr, initial_url: &str) {
        // Never redirect an inherited key after a settings change.
        if std::env::var_os("LLM_API_KEY").is_some() && cfg.llm_base_url != initial_url {
            cfg.llm_base_url.clear();
        }
        let (tx, rx) = unbounded_channel();
        self.recording = true;
        self.updates = Some(rx);
        ui.tray.send_modify(|s| s.meeting = Meeting::Recording);
        let label = "正在准备会议录音…";
        show(ui, Face::MeetingProgress(label.into()), label);
        let uid = cfg.input_uid.clone();
        let fence = ui.fence.clone();
        tokio::spawn(async move {
            let events = tx.clone();
            let result = async {
                let recording =
                    tokio::task::spawn_blocking(move || capture(uid, fence, mic, events)).await??;
                process(recording, &cfg, &asr, |label| {
                    let _ = tx.send(Update::Progress(label));
                })
                .await
            }
            .await;
            let _ = tx.send(Update::Done(result));
        });
    }

    pub fn stop(&mut self, ui: &Ui) {
        if self.recording {
            self.recording = false;
            ui.tray.send_modify(|s| s.meeting = Meeting::Processing);
            let label = "正在保存会议录音…";
            show(ui, Face::MeetingProgress(label.into()), label);
        }
    }

    pub fn busy(&self, ui: &Ui) {
        if self.recording {
            ui.show(Message::Slot("会议录音中，请先停止会议录音".into(), false));
        }
    }

    pub async fn update(&mut self, ui: &Ui) {
        let Some(rx) = &mut self.updates else {
            return std::future::pending().await;
        };
        let result = match rx.recv().await {
            Some(Update::Recording(label)) => {
                if self.recording {
                    show(
                        ui,
                        Face::Recording {
                            label: label.into(),
                            busy: false,
                            warning: false,
                        },
                        label,
                    );
                }
                return;
            }
            Some(Update::Progress(label)) => {
                self.recording = false;
                ui.tray.send_modify(|s| s.meeting = Meeting::Processing);
                show(ui, Face::MeetingProgress(label.into()), label);
                return;
            }
            Some(Update::Done(result)) => result,
            None => Err(anyhow::anyhow!("会议任务中断")),
        };
        *self = Self::default();
        ui.fence.end_meeting();
        ui.tray.send_modify(|s| s.meeting = Meeting::Idle);
        match result {
            Ok(export) => {
                let (tone, label) = if export.failed == export.windows {
                    (Tone::Error, "会议转写失败，已保留录音")
                } else if export.failed > 0 {
                    (Tone::Partial, "会议记录已保存，部分转写失败")
                } else if export.summary {
                    (Tone::Done, "会议纪要已保存")
                } else {
                    (Tone::Done, "会议逐字稿已保存")
                };
                show(ui, Face::Terminal(tone, label.into()), label);
                open(export.path);
            }
            Err(e) => {
                eprintln!("会议录音或整理失败 {e}");
                failure(ui, "会议录音或整理失败，请检查设备与文件夹");
            }
        }
    }
}

fn frames(duration: Duration) -> usize {
    (duration.as_secs_f64() * f64::from(RATE)).round() as usize
}

fn capture(
    uid: Option<String>,
    fence: Fence,
    boundary: Fence,
    events: UnboundedSender<Update>,
) -> Result<MeetingRecording> {
    let started_at = SystemTime::now();
    // Keep draining CPAL during the optional monitor's startup timeout.
    let (tx, rx) = mpsc::channel();
    let _ = std::thread::Builder::new()
        .name("meeting-monitor".into())
        .spawn(move || {
            if let Ok(handle) = LoopbackCapture::start() {
                let _ = tx.send((Instant::now(), handle));
            }
        });
    // Mic health errors are local to this recording, never a dictation epoch.
    let mut mic = Mic::start_if(uid.as_deref(), boundary.clone(), 0, None, || {
        !fence.quitting() && boundary.stop(0).is_none() && !events.is_closed()
    })?
    .context("会议录音已停止")?;
    let mut mixer = MeetingAudioMixer::new(started_at)?;
    let mut monitor = None;
    let mut first = None;
    let mut dual = false;
    let _ = events.send(Update::Recording(MIC));
    let until = loop {
        if let Some((_, at)) = boundary.stop(0) {
            break at;
        }
        if !fence.meeting_control() || fence.quitting() || events.is_closed() {
            break Instant::now();
        }
        if let Ok(pair) = rx.try_recv() {
            monitor = Some(pair);
        }
        let active = monitor.as_ref().is_some_and(|(_, h)| h.is_active());
        if active != dual {
            dual = active;
            let _ = events.send(Update::Recording(if dual { BOTH } else { MIC }));
        }
        if let Some(chunk) = mic.read()? {
            first.get_or_insert(chunk.at);
            mixer.push(&chunk.samples, None)?;
        } else {
            std::thread::sleep(Duration::from_millis(4));
        }
    };
    let tail = mic.stop()?;
    let system = monitor
        .or_else(|| rx.try_recv().ok())
        .map(|(at, h)| (at, h.stop()));
    mixer.push(&tail.samples, None)?;
    let recording = mixer.finish()?;
    if let Some((at, pcm)) = system {
        let origin = first.unwrap_or(tail.at);
        let offset = frames(at.saturating_duration_since(origin));
        let skip = frames(origin.saturating_duration_since(at)).min(pcm.len());
        let count = frames(until.saturating_duration_since(origin)).saturating_sub(offset);
        let samples = &pcm[skip..];
        if recording
            .mix_system(offset, &samples[..count.min(samples.len())])
            .is_err()
        {
            eprintln!("混音失败，已保留麦克风录音");
        }
    }
    Ok(recording)
}
