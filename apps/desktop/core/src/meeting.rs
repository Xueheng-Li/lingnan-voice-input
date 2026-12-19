//! Meeting recording, windowed ASR and optional AI minutes. Save the recording
//! before starting network work. The same WAV can be transcribed again later.
use crate::{
    asr::{self, Asr, Source},
    audio::RATE,
    config::Mode,
};
use anyhow::{Context, Result, ensure};
use hound::{SampleFormat, WavReader, WavSpec, WavWriter};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    env, fs,
    io::{BufWriter, Cursor},
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};
use tokio::sync::oneshot;
use unicode_segmentation::UnicodeSegmentation;

const PCM16: WavSpec = WavSpec {
    channels: 1,
    sample_rate: RATE,
    bits_per_sample: 16,
    sample_format: SampleFormat::Int,
};

pub fn meetings_dir() -> Result<PathBuf> {
    #[cfg(windows)]
    let root = env::var_os("LOCALAPPDATA")
        .or_else(|| env::var_os("APPDATA"))
        .map(PathBuf::from);
    #[cfg(unix)]
    let root = env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/share")));
    Ok(root
        .filter(|p| p.is_absolute())
        .context("无法确定应用数据目录")?
        .join("Voice2Text/meetings"))
}

// Use the same UTC clock for the directory name and exported metadata, even
// when a recording is reprocessed after a timezone change.
fn timestamp(start: SystemTime) -> Result<(String, String)> {
    let secs = start.duration_since(SystemTime::UNIX_EPOCH)?.as_secs();
    let mut days = secs / 86400;
    for year in 1970..=9999 {
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
        let year_days = if leap { 366 } else { 365 };
        if days >= year_days {
            days -= year_days;
            continue;
        }
        let february = if leap { 29 } else { 28 };
        let months = [31, february, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
        for (index, length) in months.into_iter().enumerate() {
            if days < length {
                let (month, day) = (index + 1, days + 1);
                let (h, m, s) = (secs / 3600 % 24, secs / 60 % 60, secs % 60);
                return Ok((
                    format!("meeting-{year}{month:02}{day:02}-{h:02}{m:02}{s:02}"),
                    format!("{year}-{month:02}-{day:02} {h:02}:{m:02} UTC"),
                ));
            }
            days -= length;
        }
    }
    anyhow::bail!("会议日期超出范围")
}

#[derive(Clone, Debug)]
pub struct MeetingRecording {
    pub wav_path: PathBuf,
    pub started_at: SystemTime,
}

impl MeetingRecording {
    /// Replace the microphone WAV only after the mixed file is complete.
    /// The monitor starts independently, so its first sample may be delayed.
    pub fn mix_system(&self, offset: usize, system: &[i16]) -> Result<()> {
        if system.is_empty() {
            return Ok(());
        }
        let tmp = self.wav_path.with_file_name("mix.tmp");
        let mut mixer = MeetingAudioMixer {
            recording: self.clone(),
            writer: WavWriter::create(&tmp, PCM16)?,
        };
        let mut pos = 0;
        let mut track = system.iter().map(|&v| v as f32 / 32768.);
        for block in crate::audio::read_wav(&self.wav_path)? {
            let mic = block?;
            let prefix = offset.saturating_sub(pos).min(mic.len());
            mixer.push(&mic[..prefix], None)?;
            let samples: Vec<_> = track.by_ref().take(mic.len() - prefix).collect();
            mixer.push(&mic[prefix..], Some(&samples))?;
            pos += mic.len();
        }
        while pos < offset {
            let silence = (offset - pos).min(8192);
            mixer.push(&[0.; 8192][..silence], None)?;
            pos += silence;
        }
        loop {
            let samples: Vec<_> = track.by_ref().take(8192).collect();
            if samples.is_empty() {
                break;
            }
            mixer.push(&[], Some(&samples))?;
        }
        mixer.finish()?;
        fs::rename(tmp, &self.wav_path)?;
        Ok(())
    }
}

/// Disk-backed mixer for time-aligned blocks of normalized 16 kHz mono audio.
pub struct MeetingAudioMixer {
    recording: MeetingRecording,
    writer: WavWriter<BufWriter<fs::File>>,
}

impl MeetingAudioMixer {
    pub fn new(started_at: SystemTime) -> Result<Self> {
        Self::in_dir(&meetings_dir()?, started_at)
    }

    /// The parent is the meetings directory. Never overwrite a previous session.
    pub fn in_dir(parent: &Path, started_at: SystemTime) -> Result<Self> {
        let (name, _) = timestamp(started_at)?;
        fs::create_dir_all(parent)?;
        let mut dir = parent.join(&name);
        let mut suffix = 1;
        let builder = &mut fs::DirBuilder::new();
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(builder, 0o700);
        loop {
            match builder.create(&dir) {
                Ok(()) => break,
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                    suffix += 1;
                    dir = parent.join(format!("{name}-{suffix}"));
                }
                Err(e) => return Err(e.into()),
            }
        }
        let wav_path = dir.join("recording.wav");
        Ok(Self {
            writer: WavWriter::create(&wav_path, PCM16)?,
            recording: MeetingRecording {
                wav_path,
                started_at,
            },
        })
    }

    /// Average overlapping frames. Pass through the longer tail at unity gain.
    /// Blocks must start at the same instant, with silence for missing frames.
    pub fn push(&mut self, mic: &[f32], system: Option<&[f32]>) -> Result<()> {
        let system = system.unwrap_or_default();
        let longer = if mic.len() >= system.len() {
            mic
        } else {
            system
        };
        let previous = self.writer.duration();
        ensure!(
            longer.len() <= ((u32::MAX - 36) / 2 - previous) as usize,
            "录音超出 WAV 容量"
        );
        let overlap = mic.len().min(system.len());
        let mix = mic.iter().zip(system).map(|(&a, &b)| (a + b) * 0.5);
        for value in mix.chain(longer[overlap..].iter().copied()) {
            self.writer
                .write_sample((value.clamp(-1., 1.) * 32767.).round() as i16)?;
        }
        // Periodically update the header so an interrupted session is playable.
        if self.writer.duration() / (15 * RATE) != previous / (15 * RATE) {
            self.writer.flush()?;
        }
        Ok(())
    }

    pub fn finish(self) -> Result<MeetingRecording> {
        self.writer.finalize()?;
        Ok(self.recording)
    }
}

pub fn write_meeting_wav(
    started_at: SystemTime,
    mic: &[f32],
    system: Option<&[f32]>,
) -> Result<MeetingRecording> {
    let mut mixer = MeetingAudioMixer::new(started_at)?;
    mixer.push(mic, system)?;
    mixer.finish()
}

pub type SpeakerLabels = oneshot::Receiver<Vec<Option<String>>>;

/// Optional adapter. Start background identification with the configured URL,
/// WAV path and window length in seconds. Return one display name per window.
/// Late/unavailable results never delay ASR. No audio is sent by default.
pub struct Diarization<'a> {
    pub base_url: &'a str,
    pub start: fn(&str, &Path, u32) -> SpeakerLabels,
}

pub struct MeetingOptions<'a> {
    pub window_secs: u32,
    pub hotwords: Option<&'a str>,
    pub diarization: Option<Diarization<'a>>,
}

impl Default for MeetingOptions<'_> {
    fn default() -> Self {
        Self {
            window_secs: 45,
            hotwords: None,
            diarization: None,
        }
    }
}

#[derive(Debug)]
pub struct MeetingSegment {
    pub start: Duration,
    pub end: Duration,
    pub speaker: Option<String>,
    /// Empty on silence or failure. Preserve the window to keep timestamps aligned.
    pub text: String,
    pub failure: Option<asr::Failure>,
}

#[derive(Debug)]
pub struct MeetingTranscript {
    pub duration: Duration,
    pub segments: Vec<MeetingSegment>,
}

fn elapsed(samples: u32) -> Duration {
    Duration::from_nanos(u64::from(samples) * 1_000_000_000 / u64::from(RATE))
}

/// Read and encode one PCM16 window at a time. File and format errors are
/// fatal, but recognition failures stay local to their original window.
pub async fn transcribe_meeting_wav(
    path: &Path,
    asr: &Asr,
    options: MeetingOptions<'_>,
) -> Result<MeetingTranscript> {
    let reader = WavReader::open(path)?;
    ensure!(
        reader.spec() == PCM16 && reader.duration() > 0,
        "需要非空 16 kHz 单声道 PCM16 WAV"
    );
    let window = options
        .window_secs
        .checked_mul(RATE)
        .filter(|&n| n > 0)
        .context("无效的分段时长")?;
    let labels = options
        .diarization
        .filter(|d| !d.base_url.trim().is_empty())
        .map(|d| (d.start)(d.base_url, path, options.window_secs));
    let count = reader.duration();
    let mut samples = reader.into_samples::<i16>();
    let mut segments = Vec::new();
    for start in (0..count).step_by(window as usize) {
        let end = start.saturating_add(window).min(count);
        let mut wav = Cursor::new(Vec::new());
        let mut writer = WavWriter::new(&mut wav, PCM16)?;
        for sample in samples.by_ref().take((end - start) as usize) {
            writer.write_sample(sample?)?;
        }
        writer.finalize()?;
        let (text, failure) = match asr
            .transcribe(
                wav.get_ref(),
                options.hotwords,
                Mode::Standard,
                Source::Manual,
            )
            .await
        {
            Ok(text) => (text, None),
            Err(e) => (String::new(), Some(e)),
        };
        segments.push(MeetingSegment {
            start: elapsed(start),
            end: elapsed(end),
            speaker: None,
            text,
            failure,
        });
    }
    if let Some(mut labels) = labels
        && let Ok(names) = labels.try_recv()
    {
        for (segment, name) in segments.iter_mut().zip(names) {
            segment.speaker = name.filter(|n| !n.trim().is_empty() && n != "unknown");
        }
    }
    Ok(MeetingTranscript {
        duration: elapsed(count),
        segments,
    })
}

// Keep the JSON schema and attribution instructions in sync with
// Voice2Text/LLMService.swift buildSummarizationPrompts.
const MINUTES_PROMPT: &str = r#"你是一个专业的会议助手。请根据会议转写文本生成结构化的会议摘要。

请严格按照以下 JSON 格式输出（不要输出其他内容）：
{
    "overview": "3-5句话的会议概述",
    "keyPoints": ["要点1", "要点2", ...],
    "decisions": ["决定1", "决定2", ...],
    "actionItems": [
        {"description": "行动项描述", "assignee": "负责人或null", "deadline": "截止日期或null"}
    ],
    "followUps": ["待跟进事项1", "待跟进事项2", ...]
}

仅记录原文中明确提及的决定、行动项和待跟进事项。不要把现状、测试或描述推断为任务，不要添加建议或猜测负责人。没有相关内容的列表使用空数组 []。"#;
const SPEAKER_PROMPT: &str = r#"说话人标注说明：转写每行可能以方括号包裹的说话人姓名开头（如 `[说话人 1]` 或用户自定义的姓名 `[张三]`），表示该行由这位说话人发言；无前缀＝紧接上一位说话人的同一发言或无法判定的片段。

请充分利用该信息：
1. overview 中如涉及立场/诉求，尽量点明由哪位说话人提出；
2. decisions / actionItems 中准确归属责任人——assignee 尽量填写对应说话人的姓名（如「张三」「说话人 2」）；无法判断时 assignee 用 null；
3. 不要臆造未在转写中出现的说话人或归属。"#;

#[derive(Clone, Default)]
pub struct LlmMinutesConfig {
    pub base_url: String,
    pub model: String,
    pub api_key: Option<String>,
}

#[derive(Debug, Deserialize, Default)]
#[serde(default, rename_all = "camelCase")]
pub struct MeetingMinutes {
    pub overview: String,
    pub key_points: Vec<String>,
    pub decisions: Vec<String>,
    pub action_items: Vec<ActionItem>,
    pub follow_ups: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub struct ActionItem {
    pub description: String,
    pub assignee: Option<String>,
    pub deadline: Option<String>,
}

fn clock(seconds: u64) -> String {
    format!("{:02}:{:02}", seconds / 60, seconds % 60)
}

impl MeetingTranscript {
    // The model receives speech only. The exported timeline also preserves
    // failed/empty windows and the original timestamps.
    fn render(&self, timeline: bool) -> String {
        let mut lines = Vec::new();
        let mut last = None;
        for seg in &self.segments {
            let mut line = String::new();
            if timeline {
                line = format!(
                    "[{} - {}] ",
                    clock(seg.start.as_secs()),
                    clock(seg.end.as_secs())
                );
            }
            if seg.text.is_empty() {
                last = None;
                if timeline {
                    line.push_str(if seg.failure.is_some() {
                        "（转写失败）"
                    } else {
                        "（未识别到语音）"
                    });
                    lines.push(line);
                }
                continue;
            }
            let speaker = seg.speaker.as_deref();
            if speaker != last
                && let Some(name) = speaker
            {
                if timeline && matches!(name, "我" | "对方" | "双方") {
                    line.push_str(&format!("{name}："));
                } else {
                    line.push_str(&format!("[{}] ", single_line(name)));
                }
            }
            last = speaker;
            line.push_str(&single_line(&seg.text));
            lines.push(line);
        }
        lines.join(if timeline { "  \n" } else { "\n" })
    }
}

/// Missing configuration, empty input, timeouts and unusable responses all
/// mean transcript-only export. The original transcript is never consumed.
pub async fn generate_meeting_minutes(
    transcript: &MeetingTranscript,
    config: Option<&LlmMinutesConfig>,
) -> Option<MeetingMinutes> {
    request_minutes(transcript, config?, Duration::from_secs(60)).await
}

async fn request_minutes(
    transcript: &MeetingTranscript,
    config: &LlmMinutesConfig,
    timeout: Duration,
) -> Option<MeetingMinutes> {
    if config.model.trim().is_empty() || config.base_url.trim().is_empty() {
        return None;
    }
    let speech = transcript.render(false);
    if speech.is_empty() {
        return None;
    }
    let url = crate::llm::endpoint(&config.base_url).ok()?;
    let mut system = MINUTES_PROMPT.to_owned();
    if transcript.segments.iter().any(|s| s.speaker.is_some()) {
        system.push_str("\n\n");
        system.push_str(SPEAKER_PROMPT);
    }
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(timeout)
        .build()
        .ok()?;
    let mut request = client.post(url).json(&json!({
        "model":config.model.trim(), "temperature":0.3, "max_tokens":4096,
        "messages":[
            {"role":"system","content":system},
            {"role":"user","content":format!("以下是会议转写文本，请生成会议摘要：\n\n{speech}")},
        ]
    }));
    if let Some(token) = config
        .api_key
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        request = request.bearer_auth(token);
    }
    let response: Value = request
        .send()
        .await
        .ok()?
        .error_for_status()
        .ok()?
        .json()
        .await
        .ok()?;
    let content = response["choices"][0]["message"]["content"].as_str()?;
    let answer = content.rsplit("</think>").next()?.trim();
    let summary: MeetingMinutes = serde_json::from_str(
        answer
            .trim_start_matches("```json")
            .trim_matches('`')
            .trim(),
    )
    .ok()?;
    (!summary.overview.trim().is_empty()
        || !summary.key_points.is_empty()
        || !summary.decisions.is_empty()
        || !summary.action_items.is_empty()
        || !summary.follow_ups.is_empty())
    .then_some(summary)
}

fn single_line(text: &str) -> String {
    text.trim().replace("\r\n", " ").replace(['\r', '\n'], " ")
}

fn summary_text(text: &str) -> String {
    let line = single_line(text);
    let mut value = line.as_str();
    while let Some(rest) = ["### ", "## ", "# ", "> ", "- ", "* ", "+ "]
        .iter()
        .find_map(|marker| value.strip_prefix(marker))
    {
        value = rest.trim_start();
    }
    value.to_owned()
}

impl MeetingMinutes {
    fn markdown(&self) -> String {
        let mut out = String::from("## 会议摘要\n\n");
        if !self.overview.is_empty() {
            out.push_str(&format!("### 概述\n{}\n\n", summary_text(&self.overview)));
        }
        let mut actions = Vec::new();
        for item in &self.action_items {
            let mut line = summary_text(&item.description);
            if let Some(who) = item.assignee.as_deref().filter(|s| !s.trim().is_empty()) {
                line.push_str(&format!("（负责人：{}）", summary_text(who)));
            }
            if let Some(date) = item.deadline.as_deref().filter(|s| !s.trim().is_empty()) {
                line.push_str(&format!(" [截止：{}]", summary_text(date)));
            }
            actions.push(line);
        }
        for (title, items) in [
            ("要点", &self.key_points),
            ("决定事项", &self.decisions),
            ("行动项", &actions),
            ("待跟进", &self.follow_ups),
        ] {
            if !items.is_empty() {
                out.push_str(&format!("### {title}\n"));
                for text in items {
                    out.push_str(&format!("- {}\n", summary_text(text)));
                }
                out.push('\n');
            }
        }
        out
    }
}

/// Write minutes.md next to recording.wav. Can be called with None before
/// contacting the LLM and again with a successful summary.
pub fn export_meeting_markdown(
    recording: &MeetingRecording,
    transcript: &MeetingTranscript,
    minutes: Option<&MeetingMinutes>,
) -> Result<PathBuf> {
    let (_, date) = timestamp(recording.started_at)?;
    let seconds = transcript.duration.as_secs();
    let duration = if seconds >= 3600 {
        format!("{}:{}", seconds / 3600, clock(seconds % 3600))
    } else {
        clock(seconds)
    };
    let chars = transcript
        .segments
        .iter()
        .map(|s| s.text.as_str())
        .collect::<Vec<_>>()
        .join("\n")
        .graphemes(true)
        .count();
    let mut md = format!("# 会议记录\n\n{date} · 时长 {duration} · {chars}字\n\n");
    if let Some(summary) = minutes {
        md.push_str(&summary.markdown());
    }
    md.push_str("## 完整转写\n\n");
    md.push_str(&transcript.render(true));
    md.push('\n');
    let path = recording.wav_path.with_file_name("minutes.md");
    let tmp = path.with_extension("md.tmp");
    fs::write(&tmp, md)?;
    fs::rename(tmp, &path)?;
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{BufRead, BufReader, Read, Write},
        net::TcpListener,
        thread,
    };

    struct TempDir(PathBuf);
    impl TempDir {
        fn new() -> Self {
            let dir = env::temp_dir().join(format!(
                "lingnan-meeting-{}-{}",
                std::process::id(),
                SystemTime::now()
                    .duration_since(SystemTime::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            fs::create_dir(&dir).unwrap();
            Self(dir)
        }
        fn mixer(&self) -> MeetingAudioMixer {
            MeetingAudioMixer::in_dir(
                &self.0,
                SystemTime::UNIX_EPOCH + Duration::from_secs(1709164800),
            )
            .unwrap()
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn delayed_monitor_preserves_mic_prefix_and_both_tails() -> Result<()> {
        for (offset, len) in [(8191, 3), (8200, 4), (0, 0), (3, 5)] {
            let dir = TempDir::new();
            let mut mixer = dir.mixer();
            mixer.push(&[0.5; 8193], None)?;
            let recording = mixer.finish()?;
            recording.mix_system(offset, &vec![-16384; len])?;
            let pcm = WavReader::open(recording.wav_path)?
                .into_samples::<i16>()
                .collect::<hound::Result<Vec<_>>>()?;
            assert_eq!(pcm.len(), 8193.max(offset + len));
            for (n, value) in pcm.iter().enumerate() {
                let expected = match (n < 8193, (offset..offset + len).contains(&n)) {
                    (true, true) | (false, false) => 0,
                    (true, false) => 16384,
                    (false, true) => -16384,
                };
                assert!((*value as i32 - expected).abs() <= 1);
            }
        }
        Ok(())
    }

    #[test]
    fn mixer_pcm16_and_collision() -> Result<()> {
        let dir = TempDir::new();
        let mut mixer = dir.mixer();
        mixer.push(&[1., -1., 0.5], Some(&[1., -1., -0.5, 0.5]))?;
        mixer.push(&[0., -0.5], Some(&[1.]))?;
        mixer.push(&[1.5], None)?;
        let path = mixer.finish()?.wav_path;
        assert!(path.ends_with("meeting-20240229-000000/recording.wav"));
        assert_ne!(dir.mixer().finish()?.wav_path, path);
        let data = fs::read(path)?;
        assert_eq!(data.len(), 44 + 7 * 2);
        assert_eq!(&data[..4], b"RIFF");
        assert_eq!(&data[8..12], b"WAVE");
        let reader = WavReader::new(Cursor::new(data))?;
        assert_eq!(reader.spec(), PCM16);
        assert_eq!(
            reader
                .into_samples::<i16>()
                .collect::<hound::Result<Vec<_>>>()?,
            [32767, -32767, 0, 16384, 16384, -16384, 32767]
        );
        Ok(())
    }

    // Read exactly Content-Length so binary WAV data never goes through UTF-8.
    fn mock(
        responses: Vec<(u16, Value)>,
        check: impl Fn(usize, &str, &[u8]) + Send + 'static,
    ) -> (String, thread::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}/v1", listener.local_addr().unwrap());
        let task = thread::spawn(move || {
            for (index, (status, response)) in responses.into_iter().enumerate() {
                let (mut socket, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(&socket);
                let head = reader
                    .by_ref()
                    .lines()
                    .map(Result::unwrap)
                    .take_while(|line| !line.is_empty())
                    .collect::<Vec<_>>()
                    .join("\n");
                let size = head
                    .to_lowercase()
                    .lines()
                    .find_map(|line| line.strip_prefix("content-length: ")?.parse::<usize>().ok())
                    .unwrap();
                let mut body = vec![0; size];
                reader.read_exact(&mut body).unwrap();
                check(index, &head, &body);
                let response = response.to_string();
                write!(socket,"HTTP/1.1 {status} mock\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{response}",response.len()).unwrap();
            }
        });
        (base, task)
    }

    #[tokio::test]
    async fn segmented_asr_keeps_tail_and_gaps() -> Result<()> {
        let dir = TempDir::new();
        let mut mixer = dir.mixer();
        let window = RATE as usize * 45;
        mixer.push(&vec![0.25; window * 3 + 24000], None)?;
        let recording = mixer.finish()?;
        let (base, server) = mock(
            vec![
                (200, json!({"text":"开会"})),
                (200, json!({"text":" "})),
                (400, json!({})),
                (200, json!({"text":"结束"})),
            ],
            move |index, head, body| {
                assert!(head.starts_with("POST /v1/audio/transcriptions "));
                let offset = body.windows(4).position(|s| s == b"RIFF").unwrap();
                let wav = WavReader::new(Cursor::new(&body[offset..])).unwrap();
                assert_eq!(wav.spec(), PCM16);
                assert_eq!(
                    wav.duration() as usize,
                    if index == 3 { 24000 } else { window }
                );
                let multipart = String::from_utf8_lossy(body);
                for key in ["context", "prompt"] {
                    assert!(multipart.contains(&format!("name=\"{key}\"\r\n\r\n岭南")));
                }
            },
        );
        let options = MeetingOptions {
            hotwords: Some("岭南"),
            diarization: Some(Diarization {
                base_url: "http://127.0.0.1:19528",
                start: |url, path, secs| {
                    assert!(url.ends_with("19528") && path.exists() && secs == 45);
                    let (tx, rx) = oneshot::channel();
                    tx.send(vec![Some("我".into()), None, None, Some("说话人 2".into())])
                        .unwrap();
                    rx
                },
            }),
            ..Default::default()
        };
        let transcript =
            transcribe_meeting_wav(&recording.wav_path, &Asr::new(&base, None)?, options).await?;
        server.join().unwrap();
        assert_eq!(transcript.duration, Duration::from_millis(136500));
        assert_eq!(transcript.segments.len(), 4);
        assert_eq!(
            transcript.segments[2].failure,
            Some(asr::Failure::Status(400))
        );
        let path = export_meeting_markdown(&recording, &transcript, None)?;
        assert_eq!(path, recording.wav_path.with_file_name("minutes.md"));
        let md = fs::read_to_string(path)?;
        assert!(!md.contains("会议摘要"));
        assert!(md.contains("2024-02-29 00:00 UTC · 时长 02:16"));
        assert!(md.contains("## 完整转写\n\n[00:00 - 00:45] 我：开会"));
        assert!(md.contains("[00:45 - 01:30] （未识别到语音）"));
        assert!(md.contains("[01:30 - 02:15] （转写失败）"));
        assert!(md.contains("[02:15 - 02:16] [说话人 2] 结束"));
        Ok(())
    }

    #[tokio::test]
    async fn custom_windows_continue_without_speaker_service() -> Result<()> {
        let dir = TempDir::new();
        let mut mixer = dir.mixer();
        mixer.push(&vec![0.25; RATE as usize * 2], None)?;
        let recording = mixer.finish()?;
        let (base, server) = mock(
            vec![(200, json!({"text":"甲"})), (200, json!({"text":"乙"}))],
            |_, _, body| {
                let form = String::from_utf8_lossy(body);
                assert!(form.contains("name=\"prompt\"\r\n\r\n岭南"));
                assert!(!form.contains("name=\"context\""));
            },
        );
        let client = Asr::new(&base, None)?.configured("whisper-1", Some(false))?;
        let options = MeetingOptions {
            window_secs: 1,
            hotwords: Some("岭南"),
            diarization: Some(Diarization {
                base_url: "http://127.0.0.1:19528",
                start: |_, _, _| oneshot::channel().1,
            }),
        };
        let t = transcribe_meeting_wav(&recording.wav_path, &client, options).await?;
        server.join().unwrap();
        assert_eq!(t.render(true), "[00:00 - 00:01] 甲  \n[00:01 - 00:02] 乙");
        Ok(())
    }

    fn transcript() -> MeetingTranscript {
        MeetingTranscript {
            duration: Duration::from_secs(90),
            segments: ["周五发布", "我负责"]
                .into_iter()
                .enumerate()
                .map(|(i, text)| MeetingSegment {
                    start: Duration::from_secs(i as u64 * 45),
                    end: Duration::from_secs((i as u64 + 1) * 45),
                    speaker: Some("张三".into()),
                    text: text.into(),
                    failure: None,
                })
                .collect(),
        }
    }

    fn config(base_url: String) -> LlmMinutesConfig {
        LlmMinutesConfig {
            base_url,
            model: "minutes".into(),
            api_key: Some("test".into()),
        }
    }

    #[tokio::test]
    async fn minutes_prompt_and_markdown() -> Result<()> {
        let summary = json!({"overview":"## 发布\n计划","keyPoints":["准备"],"decisions":["通过"],"actionItems":[{"description":"发布","assignee":"张三","deadline":"周五"}],"followUps":["复盘"]});
        let answer = json!({"choices":[{"message":{"content":format!("<think>...</think>\n```json\n{summary}\n```")}}]});
        let (base, server) = mock(vec![(200, answer)], |_, head, body| {
            assert!(head.starts_with("POST /v1/chat/completions "));
            assert!(head.to_lowercase().contains("authorization: bearer test"));
            let req: Value = serde_json::from_slice(body).unwrap();
            assert_eq!(req["model"], "minutes");
            assert_eq!(
                req["messages"][0]["content"],
                format!("{MINUTES_PROMPT}\n\n{SPEAKER_PROMPT}")
            );
            assert_eq!(
                req["messages"][1]["content"],
                "以下是会议转写文本，请生成会议摘要：\n\n[张三] 周五发布\n我负责"
            );
        });
        let t = transcript();
        let summary = generate_meeting_minutes(&t, Some(&config(base)))
            .await
            .unwrap();
        server.join().unwrap();
        let dir = TempDir::new();
        let recording = dir.mixer().finish()?;
        let path = export_meeting_markdown(&recording, &t, None)?;
        let before = fs::read_to_string(&path)?;
        export_meeting_markdown(&recording, &t, Some(&summary))?;
        let md = fs::read_to_string(path)?;
        assert!(md.contains("## 会议摘要\n\n### 概述\n发布 计划\n\n### 要点\n- 准备\n\n### 决定事项\n- 通过\n\n### 行动项\n- 发布（负责人：张三） [截止：周五]\n\n### 待跟进\n- 复盘"));
        let (_, timeline) = before.split_once("## 完整转写").unwrap();
        assert_eq!(
            timeline,
            "\n\n[00:00 - 00:45] [张三] 周五发布  \n[00:45 - 01:30] 我负责\n"
        );
        assert_eq!(md.split_once("## 完整转写").unwrap().1, timeline);
        Ok(())
    }

    #[tokio::test]
    async fn missing_failed_or_slow_llm_preserves_speech() -> Result<()> {
        let t = transcript();
        assert!(generate_meeting_minutes(&t, None).await.is_none());
        let (base, server) = mock(
            vec![
                (503, json!({})),
                (200, json!({"choices":[{"message":{"content":"bad"}}]})),
            ],
            |_, _, _| {},
        );
        let cfg = config(base);
        for _ in 0..2 {
            assert!(generate_meeting_minutes(&t, Some(&cfg)).await.is_none());
        }
        server.join().unwrap();
        let silent = TcpListener::bind("127.0.0.1:0")?;
        let cfg = config(format!("http://{}", silent.local_addr()?));
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            request_minutes(&t, &cfg, Duration::from_millis(50)),
        )
        .await?;
        assert!(result.is_none());
        assert_eq!(t.render(false), "[张三] 周五发布\n我负责");
        Ok(())
    }
}
