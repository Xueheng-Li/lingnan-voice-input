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

mod gestures;
mod live;
mod sound;
#[derive(Parser)]
#[command(about = "Voice2Text 桌面听写。默认启动托盘，受限环境可在终端按空格切换")]
struct Args {
    #[arg(long)]
    config: Option<PathBuf>,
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
    #[arg(long, default_value = "R")]
    key: char,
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
fn pipeline(settings: &Settings) -> Result<Pipeline> {
    let model = if settings.engine == Engine::Silero {
        match (
            std::env::var_os("ORT_DYLIB_PATH"),
            std::env::var_os("SILERO_MODEL"),
        ) {
            (Some(lib), Some(path)) => {
                let lib = PathBuf::from(lib);
                let path = PathBuf::from(path);
                ensure!(
                    lib.is_absolute() && path.is_absolute(),
                    "请使用模型与运行库的绝对路径"
                );
                Silero::load(&lib, &path)
                    .ok()
                    .map(|s| Box::new(s) as Box<dyn Probability>)
            }
            _ => None,
        }
    } else {
        None
    };
    let pipe = Pipeline::new(settings.clone(), model);
    if pipe.fell_back() {
        eprintln!("本次已回退能量法")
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
fn terminal(tx: lingnan_platform::desktop::Events) -> Result<Raw> {
    use crossterm::event::{self, KeyCode, KeyEventKind, KeyModifiers};
    crossterm::terminal::enable_raw_mode()?;
    let enhanced = cfg!(unix)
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

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    let mut config = if let Some(path) = &args.config {
        serde_json::from_slice(&std::fs::read(path)?)?
    } else {
        Config::default()
    };
    if let Some(url) = &args.endpoint {
        config.asr_base_url = url.clone()
    }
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
    ensure!(args.key.is_ascii_alphabetic(), "热键需为英文字母");
    ensure!(
        !args.recover_local || config.asr_base_url == Config::default().asr_base_url,
        "仅默认本地 ASR 可启用服务恢复"
    );
    let primary = Asr::new(&config.asr_base_url, std::env::var("ASR_API_KEY").ok())?
        .configured(&config.asr_model, config.asr_context)?;
    let fallback = args
        .allow_fallback
        .map(|url| {
            Asr::new(&url, std::env::var("ASR_FALLBACK_API_KEY").ok())?
                .configured(&config.fallback_model, config.fallback_context)
        })
        .transpose()?;
    let (tx, mut rx, fence) = lingnan_platform::desktop::channel();
    let _raw = std::io::stdin()
        .is_terminal()
        .then(|| terminal(tx.clone()))
        .transpose()?;
    let (status, updates) = tokio::sync::watch::channel("待命".to_owned());
    let mut ui = live::Ui {
        capture: sound::start,
        recover_local: args.recover_local,
        status,
        fence: fence.clone(),
        stdout: args.stdout,
        clipboard: Clipboard::default(),
        cards: Default::default(),
    };
    let key = args.key.to_ascii_uppercase();
    if args.seconds.is_none() {
        controls(tx.clone(), key, updates);
        eprintln!(
            "长按和多击受限，使用 Ctrl+Shift+{key} 或托盘切换。终端空格切换，p 请求本次 AI 润色，Esc 取消，c 复制最近未插入文字，v 查看卡片，q 退出\r"
        );
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !fence.capabilities().ready() {
            ensure!(
                std::time::Instant::now() < deadline,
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
            Event::Review if std::io::stderr().is_terminal() => {
                if ui.review(&mut rx).await? {
                    break;
                }
            }
            Event::Review | Event::Next | Event::Previous => (),
            Event::Cancel | Event::Wake | Event::Toggle | Event::Polish => (),
            Event::Start(id, triple) => {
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
                match result {
                    Ok(true) => break,
                    Ok(false) => (),
                    Err(e) if args.seconds.is_some() => bail!(e),
                    Err(e) => {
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
