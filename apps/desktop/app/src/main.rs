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

mod credentials;
mod gui;
#[cfg(windows)]
mod startup;
use gui::{Face, Message, Tone};
mod gestures;
mod live;
mod local_asr;
mod meeting;
mod sound;

#[cfg(windows)]
const CONTROL_HELP: &str = "无法控制听写或查看结果，请启用托盘或在终端加 --terminal 启动";
#[cfg(not(windows))]
const CONTROL_HELP: &str = "无法控制听写或查看结果，请启用托盘或从交互终端启动";

#[derive(Parser)]
#[command(
    about = "Voice2Text 桌面听写\n默认启动托盘，按 Ctrl+Shift+R 开始或停止听写。",
    disable_help_flag = true,
    help_template = "{about}\n\n用法：{usage}\n\n{all-args}"
)]
struct Args {
    /// 打开服务地址与听写设置
    #[arg(long, group = "gui", help_heading = "设置")]
    settings: bool,
    /// 打开 LLM 设置
    #[arg(long, group = "gui", help_heading = "设置")]
    llm_settings: bool,
    /// 编辑 ASR 热词库
    #[arg(long, group = "gui", help_heading = "设置")]
    hotwords: bool,
    /// 指定 JSON 配置文件，常驻启动前请先创建
    #[arg(long, value_name = "FILE", help_heading = "设置")]
    config: Option<PathBuf>,
    /// 指定 Ctrl+Shift 组合键的末尾字母，默认 R
    #[arg(long, value_name = "LETTER", help_heading = "设置")]
    key: Option<char>,
    /// 连接交互终端，可用 start /wait 等待程序退出
    #[cfg(windows)]
    #[arg(long, help_heading = "设置", conflicts_with_all=["gui","wav","meeting_wav","dry_run","self_check","list_devices","seconds"])]
    terminal: bool,

    /// 离线检查音频处理，不启用麦克风或请求识别服务
    #[arg(long, help_heading = "检查")]
    self_check: bool,
    /// 同 --self-check，两者均可配合 --wav 检查文件
    #[arg(long, help_heading = "检查")]
    dry_run: bool,
    /// 列出输入设备的标识和名称
    #[arg(long, help_heading = "检查")]
    list_devices: bool,
    /// 离线演示听写状态与卡片，不录音
    #[arg(long, group = "gui", help_heading = "检查")]
    gui_demo: bool,
    /// 显示项目的 MIT 许可全文
    #[arg(long, exclusive = true, help_heading = "检查")]
    license: bool,
    /// 显示帮助
    #[arg(short = 'h', long, action = clap::ArgAction::Help, help_heading = "检查")]
    help: Option<bool>,

    /// 将单声道或双声道 PCM16 WAV 发给识别服务，正文写入标准输出
    #[arg(long, value_name = "FILE", help_heading = "转写")]
    wav: Option<PathBuf>,
    /// 将已有 PCM16 WAV 转为会议录音并导出纪要，不打开麦克风
    #[arg(long, value_name="FILE", help_heading="转写", conflicts_with_all=["gui","wav","listen","dry_run","self_check","list_devices","allow_fallback"])]
    meeting_wav: Option<PathBuf>,
    /// 与 --meeting-wav 混合的系统音轨（PCM16 WAV）
    #[arg(
        long,
        value_name = "FILE",
        help_heading = "转写",
        requires = "meeting_wav"
    )]
    meeting_system_wav: Option<PathBuf>,
    /// 启动后立即录音
    #[arg(long, help_heading = "转写")]
    listen: bool,
    /// 录制指定秒数，与 --listen 和 --stdout 一起使用
    #[arg(long, requires = "listen", value_name = "N", help_heading = "转写")]
    seconds: Option<u64>,
    /// 定时录音只输出文字，不自动插入或复制
    #[arg(long, requires = "seconds", help_heading = "转写")]
    stdout: bool,

    /// 覆盖主服务地址，远端需使用 HTTPS
    #[arg(long, value_name = "URL", help_heading = "服务")]
    endpoint: Option<String>,
    /// 允许将麦克风音频和启用的热词发往备用服务
    #[arg(long, value_name = "URL", help_heading = "服务")]
    allow_fallback: Option<String>,
    /// 切换到备用服务时尝试启动已安装的本机服务，仅适用于默认本机地址，需指定 --allow-fallback
    #[arg(long, requires = "allow_fallback", help_heading = "服务")]
    recover_local: bool,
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
        if let Some(p) = explicit {
            return (p.is_absolute() && p.is_file()).then_some(p);
        }
        let parent = exe.as_ref()?.parent()?;
        if !parent.is_absolute() {
            return None;
        }
        let parent = parent.canonicalize().ok()?;
        let path = parent.join(name);
        let meta = path.symlink_metadata().ok()?;
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
            if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
                return None;
            }
        }
        if !meta.is_file() {
            return None;
        }
        let resolved = path.canonicalize().ok()?;
        (resolved.parent() == Some(parent.as_path())).then_some(resolved)
    };
    Some((
        locate(runtime, ORT_FILE)?,
        locate(model, "silero_vad.onnx")?,
    ))
}

fn installed_vad_files() -> Option<(PathBuf, PathBuf)> {
    vad_files(
        std::env::current_exe().ok(),
        std::env::var_os("ORT_DYLIB_PATH").map(PathBuf::from),
        std::env::var_os("SILERO_MODEL").map(PathBuf::from),
    )
}

fn pipeline(settings: &Settings) -> Result<Pipeline> {
    let detector = if settings.engine == Engine::Silero {
        installed_vad_files()
            .and_then(|(lib, path)| Silero::load(&lib, &path).ok())
            .map(|s| Box::new(s) as Box<dyn Probability>)
    } else {
        None
    };
    let pipe = Pipeline::new(settings.clone(), detector);
    if pipe.fell_back()
        && std::env::var_os("ORT_DYLIB_PATH").is_some()
        && std::env::var_os("SILERO_MODEL").is_some()
    {
        eprintln!("未加载 Silero，本次按音量切段");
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
    let asr = Asr::new(
        &cfg.asr_base_url,
        if offline {
            None
        } else {
            credentials::primary(cfg)?
        },
    )?
    .configured(&cfg.asr_model, cfg.asr_context)?;
    let llm = if offline {
        None
    } else {
        credentials::refiner(cfg).await
    };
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
                let clean = match &llm {
                    Some(client) => client.refine(clean).await,
                    None => clean,
                };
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
        eprintln!("双击 F8 开始听写，按住 F9 说话，短按锁定\r")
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

impl Args {
    fn graphical(&self) -> bool {
        self.settings || self.llm_settings || self.hotwords || self.gui_demo
    }
    fn resident(&self) -> bool {
        !self.graphical()
            && !self.license
            && !self.list_devices
            && !self.dry_run
            && !self.self_check
            && self.wav.is_none()
            && self.meeting_wav.is_none()
            && self.seconds.is_none()
    }
}
fn main() -> Result<()> {
    let parsed = Args::try_parse();
    #[cfg(windows)]
    if startup::needs_console(&parsed, std::env::args_os().len() > 1) {
        startup::attach_console()?;
    }
    let args = parsed.unwrap_or_else(|e| e.exit());
    if args.license {
        // Keep the notice in the binary even when the EXE is distributed alone.
        use std::io::Write;
        std::io::stdout().write_all(include_bytes!("../../../../LICENSE"))?;
        return Ok(());
    }
    #[cfg(windows)]
    let notify =
        (args.resident() || args.graphical()) && !args.terminal && !startup::has_error_output();
    let result = run(args);
    #[cfg(windows)]
    if notify && let Err(e) = &result {
        startup::alert(&e.to_string());
    }
    result
}

// Install SIGTERM before starting a child. Keep this future across events
// so a signal during dictation or card review also follows the normal exit path.
fn shutdown_signal() -> std::io::Result<impl Future<Output = ()>> {
    #[cfg(target_os = "linux")]
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    Ok(async move {
        #[cfg(target_os = "linux")]
        tokio::select! {
            _ = terminate.recv() => (),
            _ = tokio::signal::ctrl_c() => (),
        }
        #[cfg(windows)]
        let _ = tokio::signal::ctrl_c().await;
    })
}

#[tokio::main]
async fn run(args: Args) -> Result<()> {
    #[cfg(windows)]
    let _instance = if args.resident() {
        if args.terminal {
            ensure!(
                std::io::stdin().is_terminal(),
                "请在交互式终端中启动 --terminal"
            );
        }
        Some(startup::Instance::acquire("Local\\Voice2Text.Tray")?)
    } else {
        None
    };
    let path = match &args.config {
        Some(path) => path.clone(),
        None => gui::settings::default_path()?,
    };
    if args.graphical() {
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
            lingnan_platform::linux::init_settings();
        }
        return gui::standalone(
            path,
            if args.gui_demo {
                Message::Demo
            } else if args.llm_settings {
                Message::LlmSettings
            } else {
                Message::Settings(args.hotwords)
            },
        );
    }
    let read_config = || -> Result<Config> {
        let mut config = gui::settings::load(&path, args.config.is_none())?;
        if let Some(url) = &args.endpoint {
            if config.asr_base_url != *url {
                config.asr_credential = None;
            }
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
    if let Some(wav) = &args.meeting_wav {
        return meeting::file(wav, args.meeting_system_wav.as_deref(), &config).await;
    }
    let key = args.key.unwrap_or(config.hotkey).to_ascii_uppercase();
    ensure!(key.is_ascii_alphabetic(), "热键需为英文字母");
    let initial_llm_url = config.llm_base_url.clone();
    let clients = |cfg: &Config| -> Result<_> {
        ensure!(
            !args.recover_local || cfg.asr_base_url == Config::default().asr_base_url,
            "仅默认本地 ASR 可启用服务恢复"
        );
        ensure!(
            cfg.asr_base_url == config.asr_base_url || std::env::var_os("ASR_API_KEY").is_none(),
            "已配置访问令牌，更改地址后请重启"
        );
        let primary = Asr::new(&cfg.asr_base_url, credentials::primary(cfg)?)?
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
    // A missing keyring entry must not take the repair UI down with it.
    // Start still re-reads and validates both clients before opening the mic.
    let initial_status = match clients(&config) {
        Ok(_) => "待命",
        Err(e) if args.resident() && !args.stdout && config.asr_credential.is_some() => {
            eprintln!("听写设置错误 {e}");
            "请打开「ASR 服务地址设置…」，检查访问令牌或恢复默认"
        }
        Err(e) => return Err(e),
    };
    let (tx, mut rx, fence) = lingnan_platform::desktop::channel();
    let _raw = std::io::stdin()
        .is_terminal()
        .then(|| terminal(tx.clone(), config.terminal_gestures))
        .transpose()?;
    let (status, updates) = tokio::sync::watch::channel(initial_status.to_owned());
    #[cfg(target_os = "linux")]
    if !args.stdout {
        lingnan_platform::linux::init_insertion();
    }
    let mut initial = lingnan_platform::tray::State::new(&config, args.endpoint.as_deref());
    // A single-file install is already known to need energy segmentation.
    // Defer loading native code until recording and retry on every start.
    initial.fell_back = installed_vad_files().is_none();
    let (tray, snapshots) = tokio::sync::watch::channel(initial);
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
            eprintln!("空格开始或停止听写，Esc 取消，v 查看听写卡片，q 退出\r");
        }
        let started = std::time::Instant::now();
        #[cfg(target_os = "linux")]
        let mut requested = false;
        loop {
            let caps = fence.capabilities();
            if caps.ready() || (caps.recovering && !args.listen) {
                break;
            }
            #[cfg(target_os = "linux")]
            if !requested && ui.gui.is_some() && started.elapsed() >= Duration::from_millis(750) {
                requested = true;
                ui.show(Message::Controls(tx.clone(), ui.status.subscribe()));
            }
            ensure!(
                started.elapsed() < Duration::from_secs(if ui.gui.is_some() { 5 } else { 2 }),
                CONTROL_HELP
            );
            tokio::time::sleep(Duration::from_millis(20)).await
        }
    }
    let mut shutdown = std::pin::pin!(shutdown_signal()?);
    let _local_asr = if args.resident() {
        local_asr::start(&config, ui.status.clone())
    } else {
        None
    };
    if args.listen {
        tx.emit(Event::Toggle)
    }
    // Only actual controls keep the channel alive. Timed capture has its own stop.
    let _timer = args.seconds.map(|_| tx.clone());
    drop(tx);
    let mut meeting = meeting::Controller::default();
    loop {
        let caps = fence.capabilities();
        ensure!(args.stdout || caps.ready() || caps.recovering, CONTROL_HELP);
        if fence.quitting() {
            break;
        }
        let cmd = tokio::select! {
            e=rx.recv()=>e.context(CONTROL_HELP)?,
            _=meeting.update(&ui)=>continue,
            _=&mut shutdown=>break
        };
        match cmd {
            Event::Quit => break,
            Event::StartMeeting => {
                if !fence.meeting_control() {
                    continue;
                }
                let Some(mic) = fence.begin_meeting() else {
                    continue;
                };
                match read_config().and_then(|cfg| Ok((clients(&cfg)?.0, cfg))) {
                    Ok((primary, cfg)) => meeting.start(&ui, mic, cfg, primary, &initial_llm_url),
                    Err(_) => {
                        fence.end_meeting();
                        meeting::failure(&ui, "无法读取会议设置，请检查配置与访问令牌");
                    }
                }
            }
            Event::StopMeeting => meeting.stop(&ui),
            Event::MeetingBusy => meeting.busy(&ui),
            Event::OpenMeetings => meeting::open_folder(),
            Event::Copy => ui.copy(),
            Event::LlmSettings | Event::Template => {
                if fence.active().is_none() {
                    ui.show(if matches!(cmd, Event::Template) {
                        Message::Template
                    } else {
                        Message::LlmSettings
                    })
                }
            }
            Event::HotkeySettings => {
                if fence.active().is_none() {
                    ui.show(Message::HotkeySettings)
                }
            }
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
            Event::Review if ui.gui.is_some() && tray.borrow().gui => ui.show(Message::Review),
            Event::Review if !meeting.active() && std::io::stderr().is_terminal() => {
                if tokio::select! {
                    result = ui.review(&mut rx) => result?,
                    _ = &mut shutdown => true,
                } {
                    break;
                }
            }
            Event::Review | Event::Next | Event::Previous => (),
            Event::Cancel | Event::Wake | Event::Toggle | Event::Polish => (),
            Event::Start(id, triple) => {
                let reload = read_config().and_then(|cfg| Ok((clients(&cfg)?, cfg)));
                let ((primary, fallback), mut config) = match reload {
                    Ok(result) => result,
                    Err(e) if args.stdout => return Err(e),
                    Err(e) => {
                        fence.commit(id);
                        let label = "无法读取听写设置，请检查配置与访问令牌或恢复默认".to_string();
                        ui.show(Message::State(Face::Terminal(Tone::Error, label.clone())));
                        ui.status.send_replace(label);
                        eprintln!("听写设置错误 {e}\r");
                        continue;
                    }
                };
                tray.send_modify(|s| s.refresh(&config));
                if std::env::var_os("LLM_API_KEY").is_some()
                    && config.llm_base_url != initial_llm_url
                {
                    config.auto_polish = false;
                    eprintln!("LLM 地址已改变，请更新环境变量并重启");
                }
                let run = live::run(
                    (id, triple),
                    &config,
                    &primary,
                    fallback.as_ref(),
                    &mut ui,
                    &mut rx,
                    args.seconds,
                );
                let result = tokio::select! {r=run=>r,_=&mut shutdown=>{fence.cancel(id);break}};
                fence.commit(id);
                tray.send_modify(|s| {
                    // A temporary switch to standard mode applies to this session only.
                    s.mode = config.transcription_mode;
                    s.input = None;
                    s.icon = Default::default();
                    s.backup = None;
                });
                match result {
                    Ok(true) => break,
                    Ok(false) => (),
                    Err(e) if args.seconds.is_some() => bail!(e),
                    Err(e) => {
                        let label = fence.fault(id).unwrap_or("录音中断，听写已停止");
                        ui.show(Message::State(Face::Terminal(Tone::Error, label.into())));
                        ui.status.send_replace(label.into());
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
fn resident_routing() {
    for args in ["app", "app --config p", "app --listen", "app --key T"] {
        assert!(
            Args::try_parse_from(args.split_whitespace())
                .unwrap()
                .resident()
        );
    }
    for args in [
        "app --settings --config p",
        "app --hotwords",
        "app --gui-demo",
        "app --self-check",
        "app --dry-run",
        "app --list-devices",
        "app --wav x",
        "app --meeting-wav x",
        "app --meeting-wav x --meeting-system-wav y",
        "app --listen --stdout --seconds 1",
    ] {
        assert!(
            !Args::try_parse_from(args.split_whitespace())
                .unwrap()
                .resident()
        );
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
        Some((lib.canonicalize().unwrap(), model.canonicalize().unwrap()))
    );
    assert!(vad_files(exe.clone(), Some(ORT_FILE.into()), None).is_none());
    assert!(vad_files(exe.clone(), None, Some(file("missing"))).is_none());
    let other = file("override");
    std::fs::write(&other, []).unwrap();
    assert_eq!(
        vad_files(exe, Some(other.clone()), None),
        Some((other, model.canonicalize().unwrap()))
    );
}

#[test]
fn vad_automatic_discovery_rejects_links_but_allows_explicit_external_files() {
    let root = tempfile::tempdir().unwrap();
    let bin = root.path().join("bin");
    std::fs::create_dir(&bin).unwrap();
    let exe = Some(bin.join("Voice2Text"));
    for name in [ORT_FILE, "silero_vad.onnx"] {
        let outside = root.path().join(name);
        std::fs::write(&outside, []).unwrap();
        let inferred = bin.join(name);
        let other = bin.join(if name == ORT_FILE {
            "silero_vad.onnx"
        } else {
            ORT_FILE
        });
        std::fs::write(&other, []).unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(&outside, &inferred).unwrap();
        #[cfg(windows)]
        if let Err(e) = std::os::windows::fs::symlink_file(&outside, &inferred) {
            if e.raw_os_error() == Some(1314) {
                return;
            }
            panic!("{e}");
        }
        assert!(vad_files(exe.clone(), None, None).is_none());
        let explicit = Some(outside);
        assert!(
            if name == ORT_FILE {
                vad_files(exe.clone(), explicit, None)
            } else {
                vad_files(exe.clone(), None, explicit)
            }
            .is_some()
        );
        std::fs::remove_file(inferred).unwrap();
        std::fs::remove_file(other).unwrap();
    }
}
