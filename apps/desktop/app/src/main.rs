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
use tokio::sync::mpsc;

mod live;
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
    /// Ctrl+Shift+letter
    #[arg(long, default_value = "R")]
    key: char,
    /// Start microphone immediately.
    #[arg(long)]
    listen: bool,
    /// Stop after the specified number of seconds.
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
async fn file(args: &Args, cfg: &Config) -> Result<()> {
    let settings = cfg.snapshot(false, false);
    let mut pipe = pipeline(&settings)?;
    let samples = if let Some(path) = &args.wav {
        audio::read_wav(path)?
    } else {
        (0..16000).map(|n| 0.1 * (n as f32 * 0.13).sin()).collect()
    };
    let mut parts = pipe.push(&samples);
    parts.extend(pipe.finish());
    let offline = args.dry_run || args.self_check;
    let asr = Asr::new(&cfg.asr_base_url, std::env::var("ASR_API_KEY").ok())?;
    let mut full = String::new();
    for part in &parts {
        let wav = audio::wav(part)?;
        ensure!(wav.len() == 44 + part.len() * 2, "WAV 编码失败");
        if !offline {
            let result = asr
                .transcribe(&wav, settings.context(), settings.mode, false)
                .await
                .map_err(|e| anyhow::anyhow!("ASR 请求失败 {e:?}"))?;
            full.push_str(&settings.clean(&result))
        }
    }
    if offline {
        if args.wav.is_none() {
            ensure!(!parts.is_empty(), "音频自检失败")
        }
        println!(
            "OK 16000 Hz mono PCM16, {} samples, {} segments, {} discarded, {:?}",
            samples.len(),
            parts.len(),
            pipe.discarded,
            settings.mode
        )
    } else {
        println!("{full}")
    }
    Ok(())
}

struct Raw;
impl Drop for Raw {
    fn drop(&mut self) {
        let _ = crossterm::terminal::disable_raw_mode();
    }
}
fn terminal(tx: lingnan_platform::desktop::Events) -> Result<Raw> {
    use crossterm::event::{self, KeyCode, KeyEventKind, KeyModifiers};
    crossterm::terminal::enable_raw_mode()?;
    std::thread::spawn(move || {
        while !tx.is_closed() {
            match event::poll(Duration::from_millis(100)) {
                Ok(false) => continue,
                Err(_) => break,
                Ok(true) => (),
            }
            if let Ok(event::Event::Key(k)) = event::read()
                && k.kind == KeyEventKind::Press
            {
                let cmd = match k.code {
                    KeyCode::Char(' ') => Event::Toggle,
                    KeyCode::Esc => Event::Cancel,
                    KeyCode::Char('c') if k.modifiers.contains(KeyModifiers::CONTROL) => {
                        Event::Quit
                    }
                    KeyCode::Char('c') => Event::Copy,
                    KeyCode::Char('v') => Event::Review,
                    KeyCode::Left => Event::Previous,
                    KeyCode::Right => Event::Next,
                    KeyCode::Char('q') => Event::Quit,
                    _ => continue,
                };
                if tx.blocking_send(cmd).is_err() {
                    break;
                }
            }
        }
    });
    Ok(Raw)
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
    let primary = Asr::new(&config.asr_base_url, std::env::var("ASR_API_KEY").ok())?;
    let fallback = args
        .allow_fallback
        .map(|url| Asr::new(&url, std::env::var("ASR_FALLBACK_API_KEY").ok()))
        .transpose()?;
    let (tx, mut rx) = mpsc::channel(32);
    let _raw = std::io::stdin()
        .is_terminal()
        .then(|| terminal(tx.clone()))
        .transpose()?;
    let (status, updates) = tokio::sync::watch::channel("待命".to_owned());
    let mut ui = live::Ui {
        status,
        stdout: args.stdout,
        clipboard: Clipboard::default(),
        cards: Default::default(),
    };
    let key = args.key.to_ascii_uppercase();
    if args.listen {
        tx.send(Event::Toggle).await?
    }
    if args.seconds.is_none() {
        controls(tx.clone(), key, updates);
        eprintln!(
            "长按和多击受限，使用 Ctrl+Shift+{key} 或托盘切换。终端空格切换，Esc 取消，c 复制最近未插入文字，v 查看卡片，q 退出\r"
        );
    }
    let mut id = 0;
    loop {
        let cmd = tokio::select! {e=rx.recv()=>e.context("控制通道关闭")?,_=tokio::signal::ctrl_c()=>break};
        match cmd {
            Event::Quit => break,
            Event::Copy => ui.copy(),
            Event::Review if std::io::stderr().is_terminal() => {
                if ui.review(&mut rx).await? {
                    break;
                }
            }
            Event::Review | Event::Next | Event::Previous => (),
            Event::Cancel => (),
            Event::Toggle => {
                id += 1;
                let run = live::run(
                    id,
                    &config,
                    &primary,
                    fallback.as_ref(),
                    &mut ui,
                    &mut rx,
                    args.seconds,
                );
                let result = tokio::select! {r=run=>r,_=tokio::signal::ctrl_c()=>break};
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
