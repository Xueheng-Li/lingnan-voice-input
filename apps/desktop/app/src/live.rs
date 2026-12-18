use anyhow::{Context, Result, ensure};
use lingnan_core::{
    asr::{Asr, Failure},
    audio,
    config::{Config, Mode, Settings},
    insertion::{Bound, Cards, Transcript},
    session::{Job, Key, Ordered, Phase, Session},
};
use lingnan_platform::{
    Native,
    capture::Mic,
    desktop::{Clipboard, Desktop, Event},
};
use std::{
    collections::VecDeque,
    time::{Duration, Instant},
};
use tokio::{sync::mpsc::Receiver, task::JoinSet};

pub struct Ui {
    pub status: tokio::sync::watch::Sender<String>,
    pub clipboard: Clipboard,
    pub stdout: bool,
    pub cards: Cards,
}
struct ReviewScreen;
impl Drop for ReviewScreen {
    fn drop(&mut self) {
        let _ = crossterm::execute!(std::io::stderr(), crossterm::terminal::LeaveAlternateScreen);
    }
}
impl Ui {
    /// Show private content only on explicit review, never in scrollback,
    /// redirected stderr, a notification service or a tray tooltip.
    pub async fn review(&mut self, rx: &mut Receiver<Event>) -> Result<bool> {
        use crossterm::{
            cursor::MoveTo,
            execute,
            terminal::{Clear, ClearType, EnterAlternateScreen},
        };
        self.cards.reopen(0);
        if self.cards.batch.is_empty() {
            return Ok(false);
        }
        let mut index = self.cards.batch.len() - 1;
        let mut stderr = std::io::stderr();
        execute!(stderr, EnterAlternateScreen)?;
        let _screen = ReviewScreen;
        let start = Instant::now();
        let mut copied = false;
        while !self.cards.batch.is_empty() {
            let item = &self.cards.batch[index];
            let safe: String = item
                .text
                .chars()
                .filter(|c| *c == '\n' || !c.is_control())
                .collect();
            execute!(stderr, Clear(ClearType::All), MoveTo(0, 0))?;
            eprintln!(
                "【未插入的文字 {}/{}】 {}\r",
                index + 1,
                self.cards.batch.len(),
                item.reason.message()
            );
            eprintln!("{}\r", safe.replace('\n', "\r\n"));
            if copied {
                eprintln!("已复制\r")
            } else {
                eprintln!("← → 选择，c 复制当前段，Esc 收起\r")
            }
            let wait = if copied { 1600 } else { 20000 };
            let cmd = tokio::time::timeout(Duration::from_millis(wait), rx.recv()).await;
            match cmd {
                Ok(Some(Event::Previous)) => index = index.saturating_sub(1),
                Ok(Some(Event::Next)) => index = (index + 1).min(self.cards.batch.len() - 1),
                Ok(Some(Event::Copy)) => {
                    self.clipboard.write(&item.text)?;
                    self.cards.copied(start.elapsed().as_millis() as u64);
                    copied = true;
                }
                Ok(Some(Event::Quit) | None) => return Ok(true),
                _ => break,
            }
            self.cards.tick(start.elapsed().as_millis() as u64, false);
        }
        self.cards.batch.clear();
        Ok(false)
    }

    pub fn copy(&mut self) {
        self.cards.reopen(0);
        let text = self.cards.combined();
        if !text.is_empty() {
            if self.clipboard.write(&text).is_ok() {
                self.cards.copied(0);
                eprintln!("已复制最近未插入的文字\r")
            } else {
                eprintln!("剪贴板不可用\r")
            }
        }
    }
    fn finish(&mut self, settings: &Settings, t: &Transcript, failed: bool) {
        let sent = settings.send
            && t.last
                .is_some_and(|target| Native.enter(Ok(target)).is_ok());
        let copied = t
            .clipboard(settings.copy, false)
            .is_some_and(|s| self.clipboard.write(s).is_ok());
        let status = if t.withheld > 0 {
            format!(
                "已插入 {} 字 · {} 段未插入，按 c 复制最近未插入文字",
                t.inserted, t.withheld
            )
        } else if t.inserted > 0 {
            format!(
                "已插入 {} 字{}",
                t.inserted,
                if sent { "并发送" } else { "" }
            )
        } else if failed {
            "转写失败，没有插入内容".to_string()
        } else {
            "没识别到内容".to_string()
        };
        let status = format!("{status}{}", if copied { " · 全文已复制" } else { "" });
        eprintln!("【{status}】\r");
        self.status.send_replace(status);
    }
}
type Segment = Job<(Vec<u8>, Bound)>;
type Reply = (Segment, Result<String, Failure>);
enum Signal {
    Command(Option<Event>),
    Clock,
    Probe(u64, bool),
    Reply(Reply),
    Audio(Vec<f32>, usize),
}
fn dispatch(tasks: &mut JoinSet<Reply>, api: &Asr, settings: &Settings, job: Segment) {
    let api = api.clone();
    let mode = settings.mode;
    let context = settings.context().map(str::to_owned);
    tasks.spawn(async move {
        let result = api
            .transcribe(&job.payload.0, context.as_deref(), mode, job.attempts > 0)
            .await;
        (job, result)
    });
}

pub async fn run(
    id: u64,
    cfg: &Config,
    primary: &Asr,
    fallback: Option<&Asr>,
    ui: &mut Ui,
    rx: &mut Receiver<Event>,
    seconds: Option<u64>,
) -> Result<bool> {
    let mut session = Session::new(id, fallback.is_some());
    let settings = cfg.snapshot(false, false);
    if cfg.auto_polish && settings.mode == Mode::Standard {
        eprintln!("AI 润色不可用，本次改用原文转写\r")
    }
    ui.status.send_replace("准备麦克风…（Esc 可取消）".into());
    let prepare = settings.clone();
    let load = tokio::task::spawn_blocking(move || super::pipeline(&prepare));
    tokio::pin!(load);
    let mut pipe = loop {
        tokio::select! {
            biased;
            cmd=rx.recv()=>match cmd{
                Some(Event::Copy)=>ui.copy(),
                Some(Event::Review|Event::Previous|Event::Next)=>(),
                Some(Event::Cancel|Event::Toggle)=>{
                    session.cancel();
                    ui.status.send_replace("已取消".into());
                    return Ok(false)
                },
                _=>return Ok(true)
            },
            result=&mut load=>break result??
        }
    };
    let mut announced = pipe.fell_back();
    let input = Mic::start(cfg.input_uid.as_deref())?;
    if input.fallback {
        eprintln!("已改用系统默认输入设备\r")
    }
    eprintln!("【输入设备 {}】\r", input.name);
    let mut mic = Some(input);
    session.phase = Phase::Listening;
    let start = Instant::now();
    let now = || start.elapsed().as_millis() as u64;
    let mut last_audio = 0;
    let mut last_status = None;
    let mut tick = tokio::time::interval(Duration::from_millis(100));
    let mut watchdog = 4000;
    let mut active = JoinSet::new();
    let mut probes = JoinSet::new();
    let mut retry_busy = false;
    let mut retries = VecDeque::<Segment>::new();
    let mut ordered = Ordered::<(Bound, Option<String>)>::new(id);
    let mut number = 0;
    let mut transcript = Transcript::default();
    let mut output = String::new();
    let mut failed = false;
    loop {
        if mic.is_none() && active.is_empty() && retries.is_empty() {
            break;
        }
        let mut ready = vec![];
        let mut segments = vec![];
        let mut stop = false;
        let signal = tokio::select! {
            biased;
            command = rx.recv() => Signal::Command(command),
            _ = tick.tick() => Signal::Clock,
            Some(probe) = probes.join_next() => {
                let (generation, healthy) = probe?;
                Signal::Probe(generation, healthy)
            },
            Some(reply) = active.join_next() => Signal::Reply(reply?),
            audio = async { mic.as_mut().unwrap().next().await }, if mic.is_some() => {
                let (samples, backlog) = audio?;
                Signal::Audio(samples, backlog)
            }
        };
        match signal {
            Signal::Command(command) => match command.context("控制通道关闭")? {
                Event::Toggle => stop = mic.is_some(),
                Event::Copy => ui.copy(),
                Event::Review | Event::Previous | Event::Next => (),
                e @ (Event::Cancel | Event::Quit) => {
                    session.cancel();
                    active.abort_all();
                    probes.abort_all();
                    let kept = transcript.inserted;
                    ui.status.send_replace(if kept > 0 {
                        format!("已取消 · 已输入的 {kept} 字保留")
                    } else {
                        "已取消".into()
                    });
                    if kept > 0 {
                        eprintln!("【已取消 · 已输入的 {kept} 字保留】\r")
                    } else {
                        eprintln!("【已取消】\r")
                    }
                    return Ok(matches!(e, Event::Quit));
                }
            },
            Signal::Clock => {
                let ms = now();
                ui.cards.tick(ms, false);
                if let Some(input) = &mic {
                    input.check()?;
                    ensure!(
                        ms.saturating_sub(last_audio) <= 1800,
                        "录音中断，音频不完整"
                    );
                    stop = seconds.is_some_and(|s| ms >= s.saturating_mul(1000));
                    if last_status != Some(ms / 1000) {
                        let s = ms / 1000;
                        last_status = Some(s);
                        let mode = match settings.mode {
                            Mode::Standard => "原文",
                            Mode::Realtime => "实时",
                            Mode::Hybrid => "混合",
                        };
                        let route = if session.fallback { " 公网" } else { "" };
                        let duration = if s >= 3600 {
                            format!("{}:{:02}:{:02}", s / 3600, (s / 60) % 60, s % 60)
                        } else {
                            format!("{}:{:02}", s / 60, s % 60)
                        };
                        let status = format!("{duration} {mode}{route}");
                        eprint!("\r【{status}】    ");
                        ui.status.send_replace(status);
                    }
                    if ms >= watchdog {
                        watchdog = ms + 4000;
                        let event = session.tick(ms);
                        if let Some(notice) = event.notice {
                            eprintln!("\r{}\r", notice.display().0)
                        }
                        if event.probe {
                            let api = primary.clone();
                            probes.spawn(async move { (id, api.models().await.is_ok()) });
                        }
                    }
                }
                if !retry_busy && let Some(i) = retries.iter().position(|job| job.due(ms)) {
                    let job = retries.remove(i).unwrap();
                    if job.stale(id, ms) {
                        ready = ordered.submit(job.key, (job.payload.1, None))
                    } else {
                        retry_busy = true;
                        dispatch(
                            &mut active,
                            if session.fallback {
                                fallback.unwrap()
                            } else {
                                primary
                            },
                            &settings,
                            job,
                        )
                    }
                }
            }
            Signal::Probe(generation, healthy) => session.probed(generation, healthy),
            Signal::Reply((job, result)) => {
                let ms = now();
                if job.attempts > 0 {
                    retry_busy = false
                }
                if !session.accepts(job.key.session) {
                    continue;
                }
                session.outcome(
                    job.key.session,
                    ms,
                    result.as_ref().map(|_| ()).map_err(|e| *e),
                );
                let key = job.key;
                let target = job.payload.1;
                if job.stale(id, ms) {
                    ready = ordered.submit(key, (target, None))
                } else {
                    match result {
                        Ok(text) => {
                            ready = ordered.submit(key, (target, Some(settings.clean(&text))))
                        }
                        Err(e) => {
                            if e.retryable()
                                && mic.is_some()
                                && job.retry(ms, settings.mode, &mut retries)
                            {
                                continue;
                            }
                            ready = ordered.submit(key, (target, None))
                        }
                    }
                }
            }
            Signal::Audio(samples, backlog) => {
                last_audio = now();
                pipe.backlog(backlog);
                segments = pipe.push(&samples);
                if !announced && pipe.fell_back() {
                    eprintln!("本次已回退能量法\r");
                    announced = true
                }
            }
        }
        if stop {
            session.phase = Phase::Draining;
            ui.status.send_replace("识别中…".into());
            eprintln!("\r【识别中…】\r");
            segments.extend(pipe.push(&mic.take().unwrap().stop()?));
            segments.extend(pipe.finish())
        }
        for segment in segments {
            session.speech(now());
            ensure!(
                active.len() + retries.len() < 32,
                "识别队列溢出，录音不完整"
            );
            let target = if ui.stdout {
                Err(lingnan_core::insertion::Reason::Unknown)
            } else {
                Native.target()
            };
            let job = Job::new(
                Key {
                    session: id,
                    number,
                },
                (audio::wav(&segment)?, target),
            );
            number += 1;
            dispatch(
                &mut active,
                if session.fallback {
                    fallback.unwrap()
                } else {
                    primary
                },
                &settings,
                job,
            )
        }
        for (target, text) in ready {
            let Some(text) = text else {
                failed = true;
                eprintln!("有段落转写失败\r");
                continue;
            };
            if text.is_empty() {
                continue;
            }
            if ui.stdout {
                output.push_str(&text);
                continue;
            }
            if let Some(card) = transcript.record(&text, Native.insert(target, &text)) {
                eprintln!(
                    "\r【这段未插入 · {}】按 c 复制最近未插入文字\r",
                    card.reason.message()
                );
                ui.status
                    .send_replace(format!("这段未插入 · {}", card.reason.message()));
                ui.cards.add(card, now())
            }
        }
    }
    if ui.stdout {
        println!("{output}");
    } else {
        ui.finish(&settings, &transcript, failed)
    }
    ensure!(seconds.is_none() || !failed, "有段落转写失败");
    if pipe.discarded > 0 {
        eprintln!("弱音丢弃 {} 段\r", pipe.discarded)
    }
    Ok(false)
}
