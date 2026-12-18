#![cfg_attr(windows, windows_subsystem = "windows")]

use anyhow::{Context, Result, bail, ensure};
use clap::Parser;
use lingnan_core::{
    asr::Asr,
    audio,
    config::{Config, Engine, Settings},
    vad::{Pipeline, Probability, Silero},
};
use lingnan_platform::{
    capture, controls,
    desktop::{Clipboard, Event},
};
use std::{io::IsTerminal, path::PathBuf, time::Duration};

mod gui;
use gui::{Face, Message, Tone};
mod gestures;
mod live;
mod sound;
#[derive(Parser)]
#[command(about = "Voice2Text 桌面听写。默认启动托盘，受限环境可在终端按空格切换")]
struct Args {
    #[arg(long)]
    config: Option<PathBuf>,
    /// 打开服务地址与听写设置
    #[arg(long, group = "gui")]
    settings: bool,
    /// 编辑 ASR 热词库
    #[arg(long, group = "gui")]
    hotwords: bool,
    /// 离线演示胶囊和回退卡片，不启动麦克风或 ASR
    #[arg(long, group = "gui")]
    gui_demo: bool,
    /// PCM16 mono/stereo WAV. Output goes to stdout only.
    #[arg(long)]
    wav: Option<PathBuf>,
    /// Exercise local audio pipeline without HTTP or microphone access.
    #[arg(long)]
    dry_run: bool,
    #[arg(long)]
    self_check: bool,
    #[arg(long)]
    list_devices: bool,
    #[arg(long)]
    endpoint: Option<String>,
    /// Explicitly authorize sending audio and hotwords to this backup endpoint.
    #[arg(long)]
    allow_fallback: Option<String>,
    /// Request start of an installed Lingnan ASR service on failover (default local URL only).
    #[arg(long, requires = "allow_fallback")]
    recover_local: bool,
    /// Ctrl+Shift+letter
    #[arg(long)]
    key: Option<char>,
    /// Start microphone immediately.
    #[arg(long)]
    listen: bool,
    /// Stop after the specified number of seconds. Requires explicit --stdout.
    #[arg(long, requires = "listen")]
    seconds: Option<u64>,
    /// Timed microphone capture to stdout only. No insertion or clipboard.
    #[arg(long, requires = "seconds")]
    stdout: bool,
}
#[cfg(windows)]
const ORT_FILE: &str = "onnxruntime.dll";
#[cfg(not(windows))]
const ORT_FILE: &str = "libonnxruntime.so";

fn vad_files(
    exe: Option<PathBuf>,
    runtime: Option<PathBuf>,
    model: Option<PathBuf>,
) -> Option<(PathBuf, PathBuf)> {
    let locate = |explicit: Option<PathBuf>, name: &str| {
        explicit
            .or_else(|| Some(exe.as_ref()?.parent()?.join(name)))
            .filter(|p| p.is_absolute() && p.is_file())
    };
    Some((
        locate(runtime, ORT_FILE)?,
        locate(model, "silero_vad.onnx")?,
    ))
}

fn pipeline(settings: &Settings) -> Result<Pipeline> {
    let runtime = std::env::var_os("ORT_DYLIB_PATH").map(PathBuf::from);
    let model = std::env::var_os("SILERO_MODEL").map(PathBuf::from);
    let explicit = runtime.is_some() && model.is_some();
    let detector = if settings.engine == Engine::Silero {
        vad_files(std::env::current_exe().ok(), runtime, model)
            .and_then(|(lib, path)| Silero::load(&lib, &path).ok())
            .map(|s| Box::new(s) as Box<dyn Probability>)
    } else {
        None
    };
    let pipe = Pipeline::new(settings.clone(), detector);
    if explicit && pipe.fell_back() {
        eprintln!("本次已回退能量法");
    }
    Ok(pipe)
}
const TEXT_LIMIT: usize = 16 * 1024 * 1024;
fn text_budget(used: usize, next: usize) -> Result<usize> {
    let size = used.saturating_add(next);
    ensure!(
        size <= TEXT_LIMIT,
        "转写文本超过 16 MiB，已停止，请分段处理"
    );
    Ok(size)
}

async fn file(args: &Args, cfg: &Config) -> Result<()> {
    let settings = cfg.snapshot(false, false);
    let mut pipe = pipeline(&settings)?;
    let blocks: Box<dyn Iterator<Item = Result<Vec<f32>>>> = if let Some(path) = &args.wav {
        Box::new(audio::read_wav(path)?)
    } else {
        Box::new(std::iter::once(Ok((0..16000)
            .map(|n| 0.1 * (n as f32 * 0.13).sin())
            .collect())))
    };
    let offline = args.dry_run || args.self_check;
    let asr = Asr::new(&cfg.asr_base_url, std::env::var("ASR_API_KEY").ok())?
        .configured(&cfg.asr_model, cfg.asr_context)?;
    let mut full = String::new();
    let (mut samples, mut parts) = (0, 0);
    for block in blocks.map(Some).chain([None]) {
        let chunks = if let Some(block) = block {
            let data = block?;
            samples += data.len();
            pipe.push(&data)
        } else {
            pipe.finish().into_iter().collect()
        };
        for part in chunks {
            parts += 1;
            let wav = audio::wav(&part)?;
            ensure!(wav.len() == 44 + part.len() * 2, "WAV 编码失败");
            if !offline {
                let result = asr
                    .transcribe(
                        &wav,
                        settings.context(),
                        settings.mode,
                        lingnan_core::asr::Source::Automatic,
                    )
                    .await
                    .map_err(|e| match e {
                        lingnan_core::asr::Failure::Incomplete(_) => {
                            anyhow::anyhow!("ASR 返回残稿，未输出全文，请保留源文件重试")
                        }
                        other => anyhow::anyhow!("ASR 请求失败 {other:?}"),
                    })?;
                let clean = settings.clean(&result);
                text_budget(full.len(), clean.len())?;
                full.push_str(&clean)
            }
        }
    }
    if offline {
        if args.wav.is_none() {
            ensure!(parts > 0, "音频自检失败")
        }
        println!(
            "OK 16000 Hz mono PCM16, {} samples, {} segments, {} discarded, {:?}",
            samples, parts, pipe.discarded, settings.mode
        )
    } else {
        println!("{full}")
    }
    Ok(())
}

struct Raw(bool);
impl Drop for Raw {
    fn drop(&mut self) {
        if self.0 {
            let _ = crossterm::execute!(
                std::io::stderr(),
                crossterm::event::PopKeyboardEnhancementFlags
            );
        }
        let _ = crossterm::terminal::disable_raw_mode();
    }
}
fn terminal(tx: lingnan_platform::desktop::Events, gestures: bool) -> Result<Raw> {
    use crossterm::event::{self, KeyCode, KeyEventKind, KeyModifiers};
    crossterm::terminal::enable_raw_mode()?;
    let enhanced = gestures
        && cfg!(unix)
        && std::io::stderr().is_terminal()
        && crossterm::terminal::supports_keyboard_enhancement().unwrap_or(false)
        && crossterm::execute!(
            std::io::stderr(),
            event::PushKeyboardEnhancementFlags(
                event::KeyboardEnhancementFlags::REPORT_EVENT_TYPES
                    | event::KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES
            )
        )
        .is_ok();
    if enhanced {
        eprintln!("终端 F8 双击原文、三击请求 AI，F9 按住说话，短按锁定\r")
    }
    use lingnan_platform::desktop::Surface;
    let lease = tx.attach(if std::io::stderr().is_terminal() {
        Surface::Terminal
    } else {
        Surface::CopyTerminal
    });
    std::thread::spawn(move || {
        let _lease = lease;
        let mut keys = gestures::Keys::default();
        let start = std::time::Instant::now();
        while !tx.is_closed() {
            keys.tick(&tx, start.elapsed().as_millis() as u64);
            match event::poll(Duration::from_millis(25)) {
                Ok(false) => continue,
                Err(_) => break,
                Ok(true) => (),
            }
            let Ok(event) = event::read() else { break };
            if let event::Event::Key(k) = event
                && !(enhanced && keys.key(&tx, k, start.elapsed().as_millis() as u64))
                && k.kind == KeyEventKind::Press
            {
                let cmd = match k.code {
                    KeyCode::Char(' ') => Event::Toggle,
                    KeyCode::Esc => Event::Cancel,
                    KeyCode::Char('c') if k.modifiers.contains(KeyModifiers::CONTROL) => {
                        Event::Quit
                    }
                    KeyCode::Char('c') => Event::Copy,
                    KeyCode::Char('p') => Event::Polish,
                    KeyCode::Char('v') => Event::Review,
                    KeyCode::Left => Event::Previous,
                    KeyCode::Right => Event::Next,
                    KeyCode::Char('q') => Event::Quit,
                    _ => continue,
                };
                tx.emit(cmd);
            }
        }
    });
    Ok(Raw(enhanced))
}

#[cfg(any(windows, test))]
fn needs_console(args: impl Iterator<Item = std::ffi::OsString>) -> bool {
    args.skip(1)
        .any(|a| a != "--settings" && a != "--hotwords" && a != "--gui-demo")
}

#[cfg(windows)]
fn attach_console() {
    use windows_sys::Win32::{
        Storage::FileSystem::{FILE_TYPE_DISK, FILE_TYPE_PIPE, GetFileType},
        System::Console::*,
    };
    if !needs_console(std::env::args_os()) {
        return;
    }
    // SAFETY: before the runtime and clap touch stdio. Keep redirected handles
    // (including test harness pipes) even when the parent also has a console.
    unsafe {
        let saved = [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE].map(|id| {
            let handle = GetStdHandle(id);
            (
                id,
                handle,
                matches!(GetFileType(handle), FILE_TYPE_DISK | FILE_TYPE_PIPE),
            )
        });
        if AttachConsole(ATTACH_PARENT_PROCESS) != 0 {
            for (id, handle, redirected) in saved {
                if redirected {
                    SetStdHandle(id, handle);
                }
            }
        }
    }
}
fn main() -> Result<()> {
    #[cfg(windows)]
    attach_console();
    run()
}

#[tokio::main]
async fn run() -> Result<()> {
    let args = Args::parse();
    let path = match &args.config {
        Some(path) => path.clone(),
        None => gui::settings::default_path()?,
    };
    if args.settings || args.hotwords || args.gui_demo {
        ensure!(
            !(args.listen
                || args.wav.is_some()
                || args.dry_run
                || args.self_check
                || args.list_devices),
            "图形入口不能与录音或文件选项同时启用"
        );
        #[cfg(target_os = "linux")]
        if !args.gui_demo {
            lingnan_platform::linux::remote::init(false);
        }
        return gui::standalone(
            path,
            if args.gui_demo {
                Message::Demo
            } else {
                Message::Settings(args.hotwords)
            },
        );
    }
    let read_config = || -> Result<Config> {
        let mut config = gui::settings::load(&path, args.config.is_none())?;
        if let Some(url) = &args.endpoint {
            config.asr_base_url = url.clone();
        }
        Ok(config)
    };
    let config = read_config()?;
    ensure!(
        !args.listen
            || !(args.dry_run || args.self_check || args.wav.is_some() || args.list_devices),
        "麦克风模式与文件或离线检查不能同时启用"
    );
    ensure!(
        args.seconds.is_none() || args.stdout,
        "定时录音需要显式指定 --stdout，否则请使用交互听写"
    );
    if args.list_devices {
        for (id, name) in capture::inputs()? {
            println!("{id}\t{name}")
        }
        return Ok(());
    }
    if args.dry_run || args.self_check || args.wav.is_some() {
        return tokio::select! {result=file(&args,&config)=>result,_=tokio::signal::ctrl_c()=>Ok(())};
    }
    let key = args.key.unwrap_or(config.hotkey).to_ascii_uppercase();
    ensure!(key.is_ascii_alphabetic(), "热键需为英文字母");
    let clients = |cfg: &Config| -> Result<_> {
        ensure!(
            !args.recover_local || cfg.asr_base_url == Config::default().asr_base_url,
            "仅默认本地 ASR 可启用服务恢复"
        );
        ensure!(
            cfg.asr_base_url == config.asr_base_url || std::env::var_os("ASR_API_KEY").is_none(),
            "已配置访问令牌，更改地址后请重启"
        );
        let primary = Asr::new(&cfg.asr_base_url, std::env::var("ASR_API_KEY").ok())?
            .configured(&cfg.asr_model, cfg.asr_context)?;
        let fallback = args
            .allow_fallback
            .as_ref()
            .map(|url| {
                Asr::new(url, std::env::var("ASR_FALLBACK_API_KEY").ok())?
                    .configured(&cfg.fallback_model, cfg.fallback_context)
            })
            .transpose()?;
        Ok((primary, fallback))
    };
    clients(&config)?;
    let (tx, mut rx, fence) = lingnan_platform::desktop::channel();
    let _raw = std::io::stdin()
        .is_terminal()
        .then(|| terminal(tx.clone(), config.terminal_gestures))
        .transpose()?;
    let (status, updates) = tokio::sync::watch::channel("待命".to_owned());
    #[cfg(target_os = "linux")]
    if !args.stdout {
        lingnan_platform::linux::init_insertion();
    }
    let (tray, snapshots) = tokio::sync::watch::channel(lingnan_platform::tray::State::new(
        &config,
        args.endpoint.as_deref(),
    ));
    let mut ui = live::Ui {
        tray: tray.clone(),
        gui: if args.stdout {
            None
        } else {
            gui::start(path.clone(), tray.clone())
        },
        capture: sound::start,
        recover_local: args.recover_local,
        status,
        fence: fence.clone(),
        stdout: args.stdout,
        clipboard: Clipboard::default(),
        cards: Default::default(),
    };

    if args.seconds.is_none() {
        controls(tx.clone(), key, updates, snapshots);
        if _raw.is_some() {
            eprintln!("Ctrl+Shift+{key} 或空格切换听写，Esc 取消，c 复制，v 查看卡片，q 退出\r");
        }
        let started = std::time::Instant::now();
        #[cfg(target_os = "linux")]
        let mut requested = false;
        while !fence.capabilities().ready() {
            #[cfg(target_os = "linux")]
            if !requested && ui.gui.is_some() && started.elapsed() >= Duration::from_millis(750) {
                requested = true;
                ui.show(Message::Controls(tx.clone(), ui.status.subscribe()));
            }
            ensure!(
                started.elapsed() < Duration::from_secs(if ui.gui.is_some() { 5 } else { 2 }),
                "没有可用控制入口或卡片交付通道，请在终端启动或启用托盘"
            );
            tokio::time::sleep(Duration::from_millis(20)).await
        }
    }
    if args.listen {
        tx.emit(Event::Toggle)
    }
    // Only actual controls keep the channel alive. Timed capture has its own stop.
    let _timer = args.seconds.map(|_| tx.clone());
    drop(tx);
    loop {
        ensure!(
            args.stdout || fence.capabilities().ready(),
            "没有可用控制入口或卡片交付通道，请重新启用托盘或终端"
        );
        if fence.quitting() {
            break;
        }
        let cmd = tokio::select! {e=rx.recv()=>e.context("没有可用控制入口，请在终端启动或重新授权热键和托盘")?,_=tokio::signal::ctrl_c()=>break};
        match cmd {
            Event::Quit => break,
            Event::Copy => ui.copy(),
            Event::Settings(words) => {
                if fence.active().is_none() {
                    ui.show(Message::Settings(words))
                }
            }
            Event::Configure(change) => {
                if fence.active().is_none() {
                    match gui::settings::configure(path.clone(), change, &tray) {
                        Ok(()) => ui.show(Message::Reload),
                        Err(e) => {
                            let msg = "设置保存失败，请检查配置文件".to_string();
                            ui.status.send_replace(msg.clone());
                            ui.show(Message::State(Face::Terminal(Tone::Error, msg)));
                            eprintln!("{e}");
                        }
                    }
                }
            }
            Event::Review if ui.gui.is_some() => ui.show(Message::Review),
            Event::Review if std::io::stderr().is_terminal() => {
                if ui.review(&mut rx).await? {
                    break;
                }
            }
            Event::Review | Event::Next | Event::Previous => (),
            Event::Cancel | Event::Wake | Event::Toggle | Event::Polish => (),
            Event::Start(id, triple) => {
                let reload = read_config().and_then(|cfg| Ok((clients(&cfg)?, cfg)));
                let ((primary, fallback), config) = match reload {
                    Ok(result) => result,
                    Err(e) if args.stdout => return Err(e),
                    Err(e) => {
                        fence.commit(id);
                        let label = "无法读取听写设置，请检查配置或重启".to_string();
                        ui.show(Message::State(Face::Terminal(Tone::Error, label.clone())));
                        ui.status.send_replace(label);
                        eprintln!("听写设置错误 {e}\r");
                        continue;
                    }
                };
                tray.send_modify(|s| s.refresh(&config));
                let run = live::run(
                    (id, triple),
                    &config,
                    &primary,
                    fallback.as_ref(),
                    &mut ui,
                    &mut rx,
                    args.seconds,
                );
                let result =
                    tokio::select! {r=run=>r,_=tokio::signal::ctrl_c()=>{fence.cancel(id);break}};
                fence.commit(id);
                tray.send_modify(|s| {
                    s.input = None;
                    s.icon = Default::default();
                    s.fell_back = false;
                    s.backup = None;
                });
                match result {
                    Ok(true) => break,
                    Ok(false) => (),
                    Err(e) if args.seconds.is_some() => bail!(e),
                    Err(e) => {
                        ui.show(Message::State(Face::Terminal(
                            Tone::Error,
                            "录音中断，听写已停止".into(),
                        )));
                        ui.status.send_replace("录音中断，听写已停止".into());
                        eprintln!("听写已停止 {e:#}\r")
                    }
                }
                if args.seconds.is_some() {
                    break;
                }
            }
        }
    }
    Ok(())
}

#[test]
fn text_limit_precedes_partial_output() {
    assert_eq!(text_budget(TEXT_LIMIT - 1, 1).unwrap(), TEXT_LIMIT);
    assert!(text_budget(TEXT_LIMIT, 1).is_err());
    assert!(text_budget(usize::MAX, 1).is_err());
}

#[test]
fn console_routing() {
    let route = |s: &str| needs_console(s.split_whitespace().map(Into::into));
    for gui in [
        "Voice2Text",
        "app --settings",
        "app --hotwords",
        "app --gui-demo",
    ] {
        assert!(!route(gui))
    }
    for flag in [
        "--help",
        "--self-check",
        "--wav",
        "--list-devices",
        "--stdout",
        "--listen",
        "--config",
        "--invalid",
    ] {
        assert!(route(&format!("app {flag}")))
    }
}
#[test]
fn vad_search_is_local_and_respects_explicit_paths() {
    let dir = tempfile::tempdir().unwrap();
    let file = |name: &str| dir.path().join(name);
    let exe = Some(file("Voice2Text"));
    let lib = file(ORT_FILE);
    let model = file("silero_vad.onnx");
    assert!(vad_files(exe.clone(), None, None).is_none());
    std::fs::write(&model, []).unwrap();
    assert!(vad_files(exe.clone(), None, None).is_none());
    std::fs::write(&lib, []).unwrap();
    assert_eq!(
        vad_files(exe.clone(), None, None),
        Some((lib.clone(), model.clone()))
    );
    assert!(vad_files(exe.clone(), Some(ORT_FILE.into()), None).is_none());
    assert!(vad_files(exe.clone(), None, Some(file("missing"))).is_none());
    let other = file("override");
    std::fs::write(&other, []).unwrap();
    assert_eq!(
        vad_files(exe, Some(other.clone()), None),
        Some((other, model))
    );
}
