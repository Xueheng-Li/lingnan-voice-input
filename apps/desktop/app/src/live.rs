use anyhow::{Context, Result, ensure};
use lingnan_core::{
    asr::{Asr, Failure, Source},
    config::{Config, Mode, Settings},
    insertion::{Attempt, Bound, Card, CardScope, Cards, Reason, Transcript},
    session::{Job, Key, Ordered, Phase, Session},
};
use lingnan_platform::{
    Native,
    desktop::{Clipboard, Desktop, Event, Fence},
};
use std::{
    collections::VecDeque,
    time::{Duration, Instant},
};
use tokio::{sync::mpsc::Receiver, task::JoinSet};

use crate::gui::{self, Face, Message, Tone};
use lingnan_platform::tray::{Publisher, icon::Icon};
pub struct Ui {
    pub tray: Publisher,
    pub gui: Option<gui::Handle>,
    pub recover_local: bool,
    pub capture: super::sound::Capture,
    pub fence: Fence,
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
    pub fn show(&self, m: Message) {
        if let Some(gui) = &self.gui {
            gui.send(m);
        }
    }
    fn add_card(&mut self, card: Card, copied: bool) {
        if !self.stdout {
            self.show(Message::Card(card.clone(), copied));
            self.cards.remember(card);
            self.tray
                .send_modify(|s| s.recent = self.cards.recent_count());
        }
    }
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
                "【听写卡片 {}/{}】 {}\r",
                index + 1,
                self.cards.batch.len(),
                item.message()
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
                    if !self
                        .cards
                        .copy_card(index, start.elapsed().as_millis() as u64, |text| {
                            self.clipboard.write_explicit(text).is_ok()
                        })
                    {
                        self.status
                            .send_replace("剪贴板不可用，卡片已保留，可重试或手动选择正文".into());
                        eprintln!("剪贴板不可用，按 c 重试或手动选择正文\r");
                        tokio::time::sleep(Duration::from_millis(800)).await;
                        continue;
                    }
                    copied = true;
                }
                Ok(Some(Event::Start(id, _))) => {
                    self.fence.cancel(id);
                    self.fence.commit(id);
                    break;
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
        if self.gui.is_some() && self.tray.borrow().gui {
            self.show(Message::Review);
            return;
        }
        self.cards.reopen(0);
        let text = self.cards.combined();
        if !text.is_empty() {
            if self.clipboard.write_explicit(&text).is_ok() {
                self.cards.copied(0);
                let label = if self.cards.batch.iter().any(|c| c.possible_prefix) {
                    "已复制听写全文，请核对已输入部分，避免重复粘贴"
                } else {
                    "已复制最近未插入的文字"
                };
                self.status.send_replace(label.into());
                eprintln!("{label}\r")
            } else {
                self.status.send_replace("剪贴板不可用".into());
                eprintln!("剪贴板不可用\r")
            }
        }
    }

    fn cancelled(&self, kept: usize) {
        let status = if kept > 0 {
            format!("已取消 · 已输入的 {kept} 字保留")
        } else {
            "已取消".into()
        };
        eprintln!("【{status}】\r");
        self.show(Message::State(Face::Terminal(Tone::Cancel, status.clone())));
        self.status.send_replace(status);
    }
}
use crate::sound::Audio;
type Segment = Job<(Vec<u8>, Bound, Source)>;
type Reply = (Segment, Result<String, Failure>);
type Item = (Bound, Result<String, Failure>);
enum Signal {
    Command(Option<Event>),
    Clock,
    Probe(u64, bool),
    Reply(Reply),
    Refined(Key, Bound, usize, String),
    Audio(Audio),
}
// Fetch the credential only once per session, on the first eligible segment.
struct SessionRefiner {
    config: Config,
    client: tokio::sync::OnceCell<Option<lingnan_core::llm::Refiner>>,
    stop_budget: Option<Duration>,
}
impl SessionRefiner {
    async fn refine(&self, fence: &Fence, id: u64, text: String) -> String {
        // All segments share the sampling cutoff, including requests already
        // in flight and time spent unlocking the credential store.
        let expired = || {
            self.stop_budget
                .is_some_and(|budget| fence.stop(id).is_some_and(|(_, at)| at.elapsed() >= budget))
        };
        let deadline = async {
            if let Some(budget) = self.stop_budget
                && let Some(at) = fence.stopped(id).await
            {
                let until = at + budget;
                if until > Instant::now() {
                    tokio::time::sleep_until(until.into()).await;
                }
            }
        };
        tokio::select! {
            biased;
            _ = fence.invalidated(id) => String::new(),
            _ = deadline, if self.stop_budget.is_some() => text,
            reply = self.request(text.clone()) => if expired() { text } else { reply },
        }
    }

    async fn request(&self, text: String) -> String {
        match self
            .client
            .get_or_init(|| crate::credentials::refiner(&self.config))
            .await
        {
            Some(client) => client.refine(text).await,
            None => text,
        }
    }
}

fn dispatch(
    tasks: &mut JoinSet<Reply>,
    api: &Asr,
    settings: &Settings,
    job: Segment,
    fence: &Fence,
) {
    let api = api.clone();
    let mode = settings.mode;
    let context = settings.context().map(str::to_owned);
    let fence = fence.clone();
    tasks.spawn(async move {
        let source = if job.attempts > 0 {
            Source::Retry
        } else {
            job.payload.2
        };
        let result = tokio::select! {
            biased;
            _=fence.invalidated(job.key.session)=>Err(Failure::Invalid),
            result=api.transcribe(&job.payload.0,context.as_deref(),mode,source)=>result,
        };
        (job, result)
    });
}

/// Ask the service manager to start a *preinstalled* unit. No shell, endpoint
/// arguments, elevation, or second ASR process when the unit is already active.
async fn recover_local() {
    use std::process::Stdio;
    #[cfg(target_os = "linux")]
    let mut cmd = {
        let mut c = tokio::process::Command::new("/usr/bin/systemctl");
        c.args(["--user", "--no-block", "start", "lingnan-local-asr.service"]);
        c
    };
    #[cfg(target_os = "windows")]
    let mut cmd = {
        let Some(root) = std::env::var_os("SystemRoot") else {
            return;
        };
        let mut c = tokio::process::Command::new(
            std::path::PathBuf::from(root)
                .join("System32")
                .join("sc.exe"),
        );
        c.creation_flags(0x0800_0000) // CREATE_NO_WINDOW
            .args(["start", "LingnanLocalASR"]);
        c
    };
    let status = cmd
        .kill_on_drop(true)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .env_remove("LLM_API_KEY")
        .env_remove("ASR_API_KEY")
        .env_remove("ASR_FALLBACK_API_KEY")
        .status();
    if !matches!(tokio::time::timeout(Duration::from_secs(5),status).await, Ok(Ok(s)) if s.success())
    {
        eprintln!("未能确认本地服务启动，请检查服务状态\r")
    }
}
fn finish_status(t: &Transcript, failed: bool, sent: bool, copied: bool) -> String {
    if t.uncertain() {
        return "可能已输入部分文字，请核对输入框和卡片，未自动按回车".into();
    }
    if failed {
        return format!(
            "转写不完整 · 已插入 {} 字 · 有缺段或残稿，未自动按回车",
            t.inserted
        );
    }
    let head = if t.withheld > 0 {
        format!(
            "已插入 {} 字 · {} 段未插入，请核对卡片后复制",
            t.inserted, t.withheld
        )
    } else if t.inserted > 0 {
        format!(
            "已插入 {} 字{}",
            t.inserted,
            if sent { "并按回车" } else { "" }
        )
    } else {
        "没识别到内容".to_owned()
    };
    format!("{head}{}", if copied { " · 全文已复制" } else { "" })
}

fn terminal_face(t: &Transcript, failed: bool, copied: bool, status: &str) -> Face {
    let (tone, label) = if t.uncertain() {
        (Tone::Error, status.to_owned())
    } else if t.withheld > 0 {
        let suffix = if failed {
            " · 转写不完整"
        } else if copied {
            " · 全文已复制"
        } else {
            ""
        };
        (
            Tone::Partial,
            format!(
                "已插入 {} 字 · {} 段请查看听写卡片{suffix}",
                t.inserted, t.withheld
            ),
        )
    } else if t.inserted > 0 {
        (Tone::Done, status.to_owned())
    } else if failed {
        (Tone::Error, "转写失败，没有插入内容".into())
    } else {
        (Tone::Empty, status.to_owned())
    };
    Face::Terminal(tone, label)
}

#[test]
fn terminal_status_preserves_uncertain_warning_before_partial_success_and_failure() {
    let mut t = Transcript::default();
    let tone = |t: &Transcript, failed| {
        let Face::Terminal(tone, label) =
            terminal_face(t, failed, false, &finish_status(t, failed, false, false))
        else {
            unreachable!()
        };
        if failed && t.inserted > 0 && !t.uncertain() {
            assert!(label.contains("转写不完整"));
        }
        tone
    };
    assert_eq!(tone(&t, false), Tone::Empty);
    assert_eq!(tone(&t, true), Tone::Error);
    t.inserted = 2;
    assert_eq!(tone(&t, true), Tone::Done);
    t.record("留", Err(Reason::Secure));
    assert_eq!(tone(&t, true), Tone::Partial);
    t.record("疑", Err(Reason::Partial));
    assert_eq!(tone(&t, true), Tone::Error);
}

// Publish once on stop or failure, never on explicit cancellation. Keep
// display text separate from Transcript's privacy-filtered clipboard text.
#[derive(Default)]
struct SessionCard {
    // Completed ASR replies may still be waiting behind a slower segment
    // in Ordered when capture aborts. Keep them recoverable in speech order.
    waiting: std::collections::BTreeMap<u64, String>,
    next: u64,
    text: String,
    reason: Option<Reason>,
    inserted: bool,
    uncertain: bool,
    pending_focus: Option<usize>,
}
impl SessionCard {
    // Do not supersede an unconfirmed selection in this field. This guard
    // belongs to the dictation, never to the process-wide AT-SPI monitor.
    fn blocked(&self, target: Bound) -> bool {
        target.is_ok_and(|t| self.pending_focus == Some(t.focus))
    }
    fn observe_attempt(&mut self, target: Bound, attempt: &Attempt) {
        // A verified target conversion has finished reading this selection.
        // Later segments can proceed, but auto-copy and Enter remain vetoed.
        if cfg!(target_os = "linux")
            && attempt.unconfirmed()
            && attempt.result != Err(Reason::Unverified)
        {
            self.pending_focus = target.ok().map(|t| t.focus);
        }
    }
    fn segment(&mut self, session: u64, text: &str, mut card: Option<Card>) -> Option<Card> {
        self.record(text, card.as_ref());
        if let Some(item) = &mut card {
            item.scope = CardScope::Segment(session);
        }
        card
    }
    fn record(&mut self, text: &str, card: Option<&Card>) {
        self.text.push_str(text);
        if let Some(card) = card {
            self.uncertain |= card.possible_prefix;
            if self.reason.is_none()
                || matches!(
                    card.reason,
                    Reason::Secure | Reason::Unknown | Reason::Elevated | Reason::Incomplete
                )
            {
                self.reason = Some(card.reason);
            }
        } else {
            self.inserted = true
        }
    }
    fn finish(mut self, session: u64) -> Option<Card> {
        if !self.waiting.is_empty() {
            self.reason = Some(Reason::Incomplete);
            for text in self.waiting.into_values() {
                self.text.push_str(&text)
            }
        }
        Some(Card {
            scope: CardScope::Session(session),
            text: self.text,
            reason: self.reason?,
            possible_prefix: self.uncertain || self.inserted,
        })
    }
}
const AUTO_INSERT_WINDOW: Duration = Duration::from_secs(15);

struct Completion {
    copied: bool,
    status: String,
    face: Face,
}

// Guard at the last possible moment, even if the native target checks
// themselves triggered Esc. Only commit can authorize the final clipboard.
fn finalize(
    id: u64,
    fence: &Fence,
    settings: &Settings,
    t: &Transcript,
    failed: bool,
    desktop: &impl Desktop,
    copy: impl FnOnce(&str) -> bool,
) -> Option<Completion> {
    finalize_at(
        (id, fence),
        settings,
        t,
        failed,
        desktop,
        copy,
        Instant::now,
    )
}

fn finalize_at(
    (id, fence): (u64, &Fence),
    settings: &Settings,
    t: &Transcript,
    failed: bool,
    desktop: &impl Desktop,
    copy: impl FnOnce(&str) -> bool,
    now: impl Fn() -> Instant + Sync,
) -> Option<Completion> {
    if !fence.valid(id) {
        return None;
    }
    let within_deadline = || {
        fence
            .stop(id)
            .is_some_and(|(_, at)| now().saturating_duration_since(at) < AUTO_INSERT_WINDOW)
    };
    // Enter and clipboard share a commit. Native guarded() invokes this
    // after its own checks, immediately before submitting Enter.
    let decision = std::sync::OnceLock::new();
    let commit = || *decision.get_or_init(|| fence.commit(id));
    // A pending stop query is Unknown. Missing/failed snapshots never
    // authorize Enter or a clipboard write, even if ASR returned no tail.
    let stop = fence.stop(id).and_then(|(bound, _)| bound.ok());
    let eligible = !failed && !t.late && !t.private_target && !t.uncertain() && stop.is_some();
    let enter = if eligible && settings.send && t.withheld == 0 && t.last == stop {
        Some(desktop.guarded(Ok(stop.unwrap()), None, &|| within_deadline() && commit()))
    } else {
        None
    };
    let sent = matches!(enter, Some(Ok(_)));
    // Enter may have been denied or changed the focused control. Recheck
    // before the final commit, then revalidate the epoch after native I/O.
    let text = t.clipboard(
        settings.copy && eligible && !matches!(enter, Some(Err(_))),
        false,
    );
    let verified = text.is_some() && within_deadline() && desktop.target().ok() == stop;
    // Expiry can veto an outstanding action, never undo an Enter already
    // dispatched or turn a complete transcript into a failed one.
    let committed = commit();
    let copied = verified
        && committed
        && fence.still_committed(id)
        && within_deadline()
        && text.is_some_and(copy);
    committed.then(|| {
        let status = finish_status(t, failed, sent, copied);
        let face = terminal_face(t, failed, copied, &status);
        Completion {
            status,
            face,
            copied,
        }
    })
}

fn endpoint<'a>(primary: &'a Asr, fallback: Option<&'a Asr>, backup: bool) -> &'a Asr {
    if backup {
        fallback.unwrap_or(primary)
    } else {
        primary
    }
}
async fn insert(
    desktop: impl Desktop + Send + 'static,
    target: Bound,
    text: &str,
    fence: Fence,
    id: u64,
) -> Attempt {
    let content = text.to_owned();
    let (tx, reply) = tokio::sync::oneshot::channel();
    let deadline = Instant::now() + desktop.delivery_timeout();
    std::thread::spawn(move || {
        let result = desktop.deliver(target, &content, &|| {
            Instant::now() < deadline
                && !tx.is_closed()
                && fence.valid(id)
                && fence
                    .stop(id)
                    .is_none_or(|(_, at)| at.elapsed() < AUTO_INSERT_WINDOW)
        });
        let _ = tx.send(result);
    });
    match tokio::time::timeout_at(deadline.into(), reply).await {
        Ok(Ok(result)) if Instant::now() < deadline => result,
        _ => Attempt {
            result: Err(Reason::Unknown),
            dispatched: true,
        },
    }
}

fn schedule(ms: u64, next: &mut u64, session: &mut Session) -> Option<lingnan_core::session::Tick> {
    if ms < *next || session.phase != Phase::Listening {
        return None;
    }
    *next = (ms / 4000 + 1) * 4000;
    Some(session.tick(ms))
}

pub async fn run(
    start_request: (u64, bool),
    cfg: &Config,
    primary: &Asr,
    fallback: Option<&Asr>,
    ui: &mut Ui,
    rx: &mut Receiver<Event>,
    seconds: Option<u64>,
) -> Result<bool> {
    let (id, triple) = start_request;
    let mut recovery = SessionCard::default();
    let outcome = run_inner(
        (id, triple, &mut recovery),
        cfg,
        (primary, fallback),
        ui,
        rx,
        seconds,
        (|| Native, |clipboard, text| clipboard.write(text).is_ok()),
    )
    .await;
    if outcome.is_err()
        && !ui.stdout
        && !ui.fence.quitting()
        && (ui.fence.valid(id) || ui.fence.fault(id).is_some() || rx.is_closed())
        && let Some(mut card) = recovery.finish(id)
    {
        card.reason = Reason::Incomplete;
        ui.add_card(card, false);
    }
    outcome
}
async fn run_inner<D: Desktop + Send + 'static>(
    (id, triple, recovery): (u64, bool, &mut SessionCard),
    cfg: &Config,
    (primary, fallback): (&Asr, Option<&Asr>),
    ui: &mut Ui,
    rx: &mut Receiver<Event>,
    seconds: Option<u64>,
    (desktop, copy): (impl Fn() -> D, impl FnOnce(&mut Clipboard, &str) -> bool),
) -> Result<bool> {
    let fence = ui.fence.clone();
    ensure!(
        seconds.is_none() || ui.stdout,
        "定时录音需要显式指定 --stdout"
    );
    ensure!(
        ui.stdout || fence.capabilities().ready(),
        "无法显示听写结果，请启用托盘或交互终端"
    );
    let mut session = Session::new(id, fallback.is_some());
    let mut settings = cfg.snapshot(triple, cfg.llm_configured());
    let polish = settings.polish.then(|| {
        std::sync::Arc::new(SessionRefiner {
            config: Config {
                transcription_mode: settings.mode,
                ..cfg.clone()
            },
            client: tokio::sync::OnceCell::new(),
            // Leave room for a stalled leading segment and the tail to be
            // delivered serially, plus the final focus and clipboard checks.
            stop_budget: (!ui.stdout).then(|| {
                AUTO_INSERT_WINDOW
                    .saturating_sub(desktop().delivery_timeout() * 2 + Duration::from_secs(1))
            }),
        })
    });
    let mut refining = JoinSet::new();
    if cfg!(target_os = "linux") {
        settings.send = false;
    }
    if settings.degraded || cfg.auto_polish && !settings.polish && settings.mode == Mode::Standard {
        eprintln!("AI 润色不可用，本次使用原文转写\r")
    }
    ui.show(Message::State(Face::Warming(fence.capabilities().escape)));
    ui.tray.send_modify(|s| s.mode = settings.mode);
    ui.status.send_replace("准备麦克风…".into());
    let mut audio = (ui.capture)(
        id,
        fence.clone(),
        settings.clone(),
        cfg.input_uid.clone(),
        ui.stdout,
    );
    let mut start = Instant::now();
    let mut last_audio = start;
    let mut last_device = None;
    let mut watchdog = 4000;
    let mut tick = tokio::time::interval(Duration::from_millis(50));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut active = JoinSet::new();
    let mut probes = JoinSet::new();
    let mut retry_busy = false;
    let mut retries = VecDeque::<Segment>::new();
    let mut ordered = Ordered::<Item>::new(id);
    let mut number = 0;
    let mut transcript = Transcript::default();
    let mut output = String::new();
    let mut text_bytes = 0;
    let mut failed = false;
    let mut done = false;
    let mut discarded = 0;
    let mut last_status = String::new();
    let mut long_until = 0;
    let mut pending = std::collections::BTreeSet::new();
    let route = |backup: bool| endpoint(primary, fallback, backup);
    loop {
        ensure!(!rx.is_closed(), "没有可用控制入口，已停止录音");
        fence.watch_recovery(id);
        if !fence.valid(id) {
            session.cancel();
            if let Some(message) = fence.fault(id) {
                anyhow::bail!("{message}")
            }
            if fence.silent(id) {
                ui.show(Message::State(Face::Hidden));
                ui.status.send_replace("待命".into());
            } else {
                ui.cancelled(transcript.inserted);
            }
            return Ok(fence.quitting());
        }
        let ms = start.elapsed().as_millis() as u64;
        if session.phase == Phase::Listening
            && seconds.is_some_and(|s| ms >= s.saturating_mul(1000))
            && fence.stop(id).is_none()
        {
            fence.capture_stop(id, || {
                if ui.stdout {
                    Err(Reason::Unknown)
                } else {
                    desktop().target()
                }
            })
        }
        let stop = fence.stop(id);
        let mut ready = vec![];
        if let Some((_, at)) = stop {
            if session.phase != Phase::Draining {
                session.phase = Phase::Draining;
                last_status.clear();
                ui.show(Message::State(Face::Finishing(session.fallback)));
                ui.tray.send_modify(|s| s.icon = Icon::Processing);
                ui.status
                    .send_replace("已停止听写，正在识别最后一段…".into());
                eprintln!("\r【识别中…】\r");
            }
            // Only capture has a stop watchdog. Each HTTP job owns its
            // recognition deadline, independent of permission to paste.
            ensure!(
                done || last_audio.max(at).elapsed() < Duration::from_secs(15),
                "停止采集超时"
            );
        }
        if done && active.is_empty() && retries.is_empty() && refining.is_empty() {
            break;
        }
        let signal = tokio::select! {
            biased;
            command=rx.recv()=>Signal::Command(command),
            _=tick.tick()=>Signal::Clock,
            Some(probe)=probes.join_next()=>{let (id,healthy)=probe?;Signal::Probe(id,healthy)},
            Some(reply)=refining.join_next()=>{
                let (key,target,original_bytes,text)=reply?;
                Signal::Refined(key,target,original_bytes,text)
            },
            Some(reply)=active.join_next()=>Signal::Reply(reply?),
            data=audio.recv(),if !done=>{
                if !fence.valid(id){continue}
                Signal::Audio(data.context("音频线程已退出")??)
            }
        };
        if !fence.valid(id) {
            continue;
        }
        let ms = start.elapsed().as_millis() as u64;
        match signal {
            Signal::Command(Some(Event::OpenMeetings)) => crate::meeting::open_folder(),
            Signal::Command(Some(Event::Copy)) => ui.copy(),
            Signal::Command(Some(Event::Review)) => ui.show(Message::Review),
            Signal::Command(None) => anyhow::bail!("没有可用控制入口，已停止录音"),
            Signal::Command(_) => (),
            Signal::Clock => {
                let mut pump = session.phase == Phase::Draining;
                let mut backup = session.fallback;
                if session.phase != Phase::Draining {
                    let timeout = if session.phase == Phase::Starting {
                        8
                    } else {
                        3
                    };
                    ensure!(
                        last_audio.elapsed() < Duration::from_secs(timeout),
                        "音频工作线程超时，录音不完整"
                    );
                }
                if let Some(event) = schedule(ms, &mut watchdog, &mut session) {
                    pump = event.pump;
                    backup = event.retry_fallback;
                    if let Some(notice) = event.notice {
                        eprintln!("\r{}\r", notice.display().0)
                    }
                    if event.switched {
                        ui.tray.send_modify(|s| {
                            s.backup = fallback
                                .filter(|_| session.fallback)
                                .map(Asr::fallback_summary)
                        });
                    }
                    if event.switched && ui.recover_local && fence.valid(id) {
                        tokio::spawn(recover_local());
                    }
                    if event.probe {
                        let api = primary.clone();
                        probes.spawn(async move { (id, api.models().await.is_ok()) });
                    }
                }
                if !refining.is_empty()
                    && matches!(session.phase, Phase::Draining | Phase::Listening)
                {
                    let label = "AI 润色中…";
                    if last_status != label {
                        ui.status.send_replace(label.into());
                        last_status = label.into();
                    }
                    ui.show(Message::State(if session.phase == Phase::Draining {
                        Face::Refining
                    } else {
                        Face::Recording {
                            label: label.into(),
                            warning: false,
                            busy: true,
                        }
                    }));
                } else if session.phase == Phase::Listening {
                    let status = if let Some(n) = session.visible(ms) {
                        n.display().0.to_owned()
                    } else if ms < long_until {
                        "接近 300 秒上限，将自动分批转写".to_owned()
                    } else {
                        let s = ms / 1000;
                        let mode = match settings.mode {
                            Mode::Standard => "标准",
                            Mode::Realtime => "实时",
                            Mode::Hybrid => "混合",
                        };
                        let duration = if s >= 3600 {
                            format!("{}:{:02}:{:02}", s / 3600, (s / 60) % 60, s % 60)
                        } else {
                            format!("{}:{:02}", s / 60, s % 60)
                        };
                        format!(
                            "{duration} {mode}{}",
                            if session.fallback { " 备用" } else { "" }
                        )
                    };
                    let status = if fence.locked(id) {
                        format!("🔒 {status}")
                    } else {
                        status
                    };
                    ui.show(Message::State(Face::Recording {
                        label: status.clone(),
                        warning: session.visible(ms).is_some() || ms < long_until,
                        busy: settings.mode != Mode::Hybrid && !pending.is_empty(),
                    }));
                    if last_status != status {
                        eprint!("\r【{status}】    ");
                        ui.status.send_replace(
                            if session.visible(ms).is_some() || ms < long_until {
                                status.clone()
                            } else if !pending.is_empty() {
                                "听写中…（正在识别）".into()
                            } else if settings.send {
                                "听写中…（结束后自动按回车）".into()
                            } else {
                                "听写中…".into()
                            },
                        );
                        last_status = status
                    }
                }
                if pump
                    && !retry_busy
                    && let Some(i) = retries.iter().position(|j| j.due(ms))
                {
                    let job = retries.remove(i).unwrap();
                    if job.stale(id, ms) {
                        pending.remove(&job.key.number);
                        ready
                            .extend(ordered.submit(job.key, (job.payload.1, Err(Failure::Network))))
                    } else {
                        retry_busy = true;
                        dispatch(&mut active, route(backup), &settings, job, &fence)
                    }
                }
            }
            Signal::Probe(generation, healthy) => {
                session.probed(generation, healthy);
                if !session.fallback {
                    ui.tray.send_modify(|s| s.backup = None);
                }
            }
            Signal::Refined(key, target, original_bytes, text) => {
                text_bytes = super::text_budget(text_bytes - original_bytes, text.len())?;
                pending.remove(&key.number);
                if refining.is_empty() && session.phase == Phase::Draining && !pending.is_empty() {
                    last_status.clear();
                    ui.show(Message::State(Face::Finishing(session.fallback)));
                    ui.status
                        .send_replace("已停止听写，正在识别最后一段…".into());
                }
                if let Some(original) = recovery.waiting.get_mut(&key.number) {
                    *original = text.clone();
                }
                ready.extend(ordered.submit(key, (target, Ok(text))));
            }
            Signal::Reply((job, result)) => {
                if job.attempts > 0 {
                    retry_busy = false
                }
                let key = job.key;
                let target = job.payload.1;
                if !session.accepts(key.session) {
                    continue;
                }
                let stale = job.stale(id, ms);
                session.response(key.session, ms, &result, stale);
                if !stale
                    && matches!(&result,Err(e) if e.retryable())
                    && session.phase == Phase::Listening
                    && job.retry(ms, settings.mode, &mut retries)
                {
                    continue;
                }
                // Preserve overdue retry text for review without authorizing
                // a stale automatic action.
                let target = if stale { Err(Reason::Late) } else { target };
                let result = result.map(|s| settings.clean(&s));
                if let Ok(text) | Err(Failure::Incomplete(text)) = &result {
                    text_bytes = super::text_budget(text_bytes, text.len())?;
                    if !ui.stdout && !text.is_empty() {
                        recovery.waiting.insert(key.number, text.clone());
                    }
                }
                // Keep pumping audio and cancellation while a segment is refined.
                // The original stays in recovery until a complete response arrives.
                if let (Some(shared), Ok(text)) = (&polish, &result)
                    && unicode_segmentation::UnicodeSegmentation::graphemes(text.as_str(), true)
                        .nth(3)
                        .is_some()
                {
                    let shared = shared.clone();
                    let text = text.clone();
                    let fence = fence.clone();
                    refining.spawn(async move {
                        let original_bytes = text.len();
                        let refined = shared.refine(&fence, id, text).await;
                        (key, target, original_bytes, refined)
                    });
                    continue;
                }
                pending.remove(&key.number);
                ready.extend(ordered.submit(key, (target, result)));
            }
            Signal::Audio(event) => {
                last_audio = Instant::now();
                match event {
                    Audio::Ready(device) => {
                        if session.phase == Phase::Starting {
                            start = last_audio
                        }
                        if session.phase != Phase::Draining {
                            session.phase = Phase::Listening;
                            ui.tray.send_modify(|s| {
                                s.input = Some(device.clone());
                                s.icon = Icon::Recording;
                            });
                        }
                        let msg = match last_device.replace(device.clone()) {
                            None => format!("输入设备 {device}"),
                            Some(old) if old == device => "录音已恢复".into(),
                            Some(_) => format!("已切换到 {device}，录音继续"),
                        };
                        eprintln!("【{msg}】\r");
                        ui.status.send_replace(msg);
                        last_status.clear();
                    }
                    Audio::Recovering => {
                        if session.phase != Phase::Draining {
                            session.phase = Phase::Recovering;
                            ui.tray.send_modify(|s| s.icon = Icon::Recovering);
                            ui.show(Message::State(Face::Recording {
                                label: "录音中断，正在恢复".into(),
                                warning: true,
                                busy: false,
                            }));
                            ui.status.send_replace("录音中断，正在恢复".into());
                        }
                    }
                    Audio::VadFallback(fell_back) => {
                        ui.tray.send_modify(|s| s.fell_back = fell_back)
                    }
                    Audio::Long => {
                        long_until = ms + 6000;
                        let msg = "接近 300 秒上限，可停顿断句，否则将自动分批转写";
                        eprintln!("{msg}\r");
                        ui.status.send_replace(msg.into());
                    }
                    Audio::Heartbeat(level, speaking) => {
                        ui.show(Message::Level(level));
                        if speaking {
                            session.input(ms);
                        }
                    }
                    Audio::Done(n) => {
                        done = true;
                        discarded = n
                    }
                    Audio::Segment(bytes, target, final_part) => {
                        transcript.observe(target);
                        session.speech(ms);
                        ensure!(pending.len() < 32, "识别队列溢出，录音不完整");
                        let source = if final_part {
                            Source::Manual
                        } else {
                            Source::Automatic
                        };
                        let job = Job::new(
                            Key {
                                session: id,
                                number,
                            },
                            (bytes, target, source),
                        );
                        number += 1;
                        // Ordered already serializes output. Give the tail its
                        // own HTTP budget even if an earlier reply is slow.
                        pending.insert(job.key.number);
                        dispatch(&mut active, route(session.fallback), &settings, job, &fence)
                    }
                }
            }
        }
        for (target, result) in ready {
            if !fence.valid(id) || rx.is_closed() {
                break;
            }
            if !ui.stdout {
                recovery.waiting.remove(&recovery.next);
                recovery.next += 1;
            }
            let (text, incomplete) = match result {
                Ok(text) => (text, false),
                Err(e) => {
                    failed = true;
                    eprintln!("有段落转写不完整\r");
                    let Failure::Incomplete(text) = e else {
                        continue;
                    };
                    (text, true)
                }
            };
            if text.is_empty() {
                continue;
            }
            if ui.stdout {
                if !incomplete {
                    output.push_str(&text);
                }
                continue;
            }
            let expired = fence
                .stop(id)
                .is_some_and(|(_, at)| at.elapsed() >= AUTO_INSERT_WINDOW)
                || target == Err(Reason::Late);
            let card = if expired || incomplete {
                transcript.record_draft(&text, expired, incomplete)
            } else if recovery.blocked(target) {
                transcript.record(&text, Err(Reason::Unsupported))
            } else {
                let attempt = insert(desktop(), target, &text, fence.clone(), id).await;
                recovery.observe_attempt(target, &attempt);
                transcript.record_attempt(&text, attempt)
            };
            if let Some(card) = recovery.segment(id, &text, card) {
                failed |= card.possible_prefix;
                if cfg!(target_os = "linux") || transcript.late {
                    continue;
                }
                let status = format!("{} · 可手动核对全文", card.message());
                eprintln!("\r【{status}】\r");
                ui.status.send_replace(status);
                ui.show(Message::Slot("请查看听写卡片".into(), false));
                ui.add_card(card, false)
            } else {
                use unicode_segmentation::UnicodeSegmentation;
                ui.show(Message::Slot(
                    format!("已转写 {} 字", text.graphemes(true).count()),
                    true,
                ));
            }
        }
    }
    ensure!(!rx.is_closed(), "控制入口已关闭，已取消收尾");
    if ui.stdout {
        if fence.commit(id) && !failed {
            println!("{output}")
        }
    } else if let Some(Completion {
        status,
        face,
        copied,
    }) = finalize(
        id,
        &fence,
        &settings,
        &transcript,
        failed,
        &desktop(),
        |s| copy(&mut ui.clipboard, s),
    ) {
        eprintln!("【{status}】\r");
        if (cfg!(target_os = "linux") || transcript.late)
            && let Some(card) = std::mem::take(recovery).finish(id)
        {
            ui.add_card(card, copied);
        }
        ui.show(Message::State(face));
        ui.status.send_replace(status);
    } else {
        ui.cancelled(transcript.inserted)
    }
    ensure!(seconds.is_none() || !failed, "有段落转写失败");
    if discarded > 0 {
        eprintln!("弱音丢弃 {discarded} 段\r")
    }
    Ok(fence.quitting())
}

#[cfg(test)]
mod tests {
    use super::*;
    use lingnan_core::insertion::Target;
    use lingnan_platform::desktop::{Events, channel};
    #[cfg(target_os = "linux")]
    #[test]
    fn target_read_without_receipt_does_not_claim_success_or_block_new_segments() {
        let mut session = SessionCard::default();
        let mut transcript = Transcript::default();
        let attempt = Attempt {
            result: Err(Reason::Unverified),
            dispatched: true,
        };
        session.observe_attempt(Ok(SAFE), &attempt);
        let card = transcript.record_attempt("目标已读取", attempt);
        session.record("目标已读取", card.as_ref());
        assert!(!session.blocked(Ok(SAFE)));
        assert!(transcript.uncertain() && transcript.clipboard(true, false).is_none());
        assert_eq!(transcript.inserted, 0);
        assert!(!finish_status(&transcript, false, false, false).contains("已插入"));
        assert!(session.finish(1).unwrap().possible_prefix);
    }
    #[cfg(target_os = "linux")]
    #[test]
    fn unconfirmed_paste_is_scoped_to_session_and_focus() {
        let mut session = SessionCard::default();
        let mut transcript = Transcript::default();
        let attempt = Attempt {
            result: Err(Reason::Partial),
            dispatched: true,
        };
        session.observe_attempt(Ok(SAFE), &attempt);
        let card = transcript.record_attempt("未确认", attempt);
        session.record("未确认", card.as_ref());
        assert!(session.blocked(Ok(SAFE)));
        assert!(!session.blocked(Ok(Target {
            focus: SAFE.focus + 1,
            ..SAFE
        })));
        assert!(!SessionCard::default().blocked(Ok(SAFE)));
        let card = session.finish(1).unwrap();
        assert!(card.possible_prefix && card.text == "未确认");
        assert!(transcript.clipboard(true, false).is_none());
    }
    #[test]
    fn session_card_is_merged_once_and_copy_requires_clean_commit() {
        for reason in [
            Reason::Unsupported,
            Reason::Unknown,
            Reason::Elevated,
            Reason::Secure,
            Reason::Incomplete,
            Reason::Partial,
        ] {
            for enabled in [true, false] {
                let mut t = Transcript::default();
                let mut recovery = SessionCard::default();
                let (tx, _rx, fence) = channel();
                tx.emit(Event::Toggle);
                for (text, why) in [
                    ("第一段，", Reason::Unsupported),
                    ("第二段", reason),
                    ("。", Reason::Unsupported),
                ] {
                    let card = t.record(text, Err(why));
                    recovery.record(text, card.as_ref());
                }
                fence.capture_stop(1, || Ok(SAFE));
                let settings = Config {
                    copy_full_text: enabled,
                    ..Default::default()
                }
                .snapshot(false, false);
                let mut writes = vec![];
                let result = finalize(
                    1,
                    &fence,
                    &settings,
                    &t,
                    reason == Reason::Incomplete,
                    &TimedDesktop::default(),
                    |s| {
                        writes.push(s.to_owned());
                        true
                    },
                )
                .unwrap();
                let allowed = enabled && reason == Reason::Unsupported;
                assert_eq!(result.copied, allowed);
                let card = recovery.finish(1).unwrap();
                assert_eq!(card.text, "第一段，第二段。");
                assert_eq!(card.possible_prefix, reason == Reason::Partial);
                if allowed {
                    assert_eq!(writes, [card.text]);
                } else {
                    assert!(writes.is_empty());
                }
            }
        }
    }
    #[test]
    fn windows_session_recovery_replaces_segments_in_view_and_history() {
        for abort in [false, true] {
            let mut cards = Cards::default();
            let mut t = Transcript::default();
            let mut recovery = SessionCard::default();
            let mut old = t.record("上次", Err(Reason::Changed)).unwrap();
            old.scope = CardScope::Segment(1);
            cards.add(old, 0);
            let first = t.record("甲", Err(Reason::Changed));
            cards.add(recovery.segment(2, "甲", first).unwrap(), 1);
            if abort {
                // Capture failed while a later result waited for a missing segment.
                recovery.waiting.insert(2, "乙".into());
            } else {
                let last = t.record_draft("乙", true, false);
                recovery.segment(2, "乙", last);
                assert!(t.late);
            }
            let full = recovery.finish(2).unwrap();
            if abort {
                assert_eq!(full.reason, Reason::Incomplete);
            }
            cards.add(full, 2);
            assert_eq!(cards.combined(), "上次甲乙");
            cards.batch.clear();
            cards.reopen(3);
            assert_eq!(cards.combined(), "上次甲乙");
            assert_eq!(cards.batch.len(), 2);
        }
    }

    #[test]
    fn windows_late_incomplete_tail_includes_successful_prefix_once() {
        let mut t = Transcript::default();
        let mut recovery = SessionCard::default();
        let first = t.record("甲", Ok(SAFE));
        assert!(recovery.segment(1, "甲", first).is_none());
        let last = t.record_draft("乙", true, true);
        recovery.segment(1, "乙", last);
        assert!(t.late && t.clipboard(true, false).is_none());
        let full = recovery.finish(1).unwrap();
        assert_eq!(full.reason, Reason::Incomplete);
        assert!(full.possible_prefix);
        assert_eq!(full.text, "甲乙");
    }

    #[test]
    fn preserve_out_of_order_results_when_an_earlier_segment_is_lost() {
        let mut card = SessionCard::default();
        card.record("甲", None);
        card.waiting.insert(3, "丁".into());
        card.waiting.insert(2, "丙".into());
        let card = card.finish(1).unwrap();
        assert_eq!(card.text, "甲丙丁");
        assert_eq!(card.reason, Reason::Incomplete);
        assert!(card.possible_prefix);
    }
    #[test]
    fn silent_delivery_and_mixed_session_recovery() {
        let mut recovery = SessionCard::default();
        recovery.record("成功", None);
        assert!(recovery.finish(1).is_none());
        let mut recovery = SessionCard::default();
        recovery.record("成功", None);
        recovery.record(
            "后段",
            Some(&Card {
                scope: CardScope::Segment(1),
                text: "后段".into(),
                reason: Reason::Changed,
                possible_prefix: false,
            }),
        );
        let card = recovery.finish(1).unwrap();
        assert!(card.possible_prefix);
        assert_eq!(card.text, "成功后段");
    }
    struct Mock(Events);
    impl Desktop for Mock {
        fn target(&self) -> Bound {
            Ok(Target {
                pid: 1,
                window: 1,
                focus: 1,
            })
        }
        fn insert(&self, b: Bound, _: &str) -> Bound {
            self.0.emit(Event::Cancel);
            b
        }
        fn enter(&self, _: Bound) -> Bound {
            panic!("must never send")
        }
    }
    const SAFE: Target = Target {
        pid: 1,
        window: 2,
        focus: 3,
    };
    #[derive(Default)]
    struct TimedDesktop {
        elapsed_ms: std::sync::atomic::AtomicU64,
        enters: std::cell::Cell<u32>,
        delay_ms: u64,
        changed: bool,
    }
    impl Desktop for TimedDesktop {
        fn target(&self) -> Bound {
            self.elapsed_ms
                .fetch_add(self.delay_ms, std::sync::atomic::Ordering::Relaxed);
            Ok(if self.changed {
                Target { focus: 4, ..SAFE }
            } else {
                SAFE
            })
        }
        fn enter(&self, bound: Bound) -> Bound {
            self.enters.set(self.enters.get() + 1);
            bound
        }
        fn insert(&self, _: Bound, _: &str) -> Bound {
            unreachable!()
        }
    }

    #[test]
    fn unconfirmed_delivery_vetoes_enter_and_copy_even_if_focus_returns() {
        let settings = Config {
            auto_send: true,
            copy_full_text: true,
            ..Default::default()
        }
        .snapshot(false, false);
        for reason in [Reason::Partial, Reason::Unverified, Reason::Changed] {
            let (tx, _rx, fence) = channel();
            tx.emit(Event::Toggle);
            let mut transcript = Transcript::default();
            let card = transcript
                .record_attempt(
                    "未确认",
                    Attempt {
                        result: Err(reason),
                        dispatched: true,
                    },
                )
                .unwrap();
            assert!(card.possible_prefix);
            transcript.record("后段", Ok(SAFE));
            fence.capture_stop(1, || Ok(SAFE));
            let desktop = TimedDesktop::default();
            let done = finalize(1, &fence, &settings, &transcript, false, &desktop, |_| {
                panic!("unexpected copy")
            })
            .unwrap();
            assert_eq!(desktop.enters.get(), 0);
            assert!(!done.copied);
        }
    }

    #[test]
    fn deadline_and_focus_only_veto_pending_actions() {
        let settings = Config {
            auto_send: true,
            copy_full_text: true,
            ..Default::default()
        }
        .snapshot(false, false);
        for (start_ms, delay_ms, changed, sent) in [
            (15000, 0, false, false),
            (14930, 140, false, true),
            (14930, 70, false, true),
            (14930, 0, true, true),
        ] {
            let (tx, _rx, fence) = channel();
            tx.emit(Event::Toggle);
            let mut t = Transcript::default();
            t.record("安全的文字", Ok(SAFE));
            fence.capture_stop(1, || Ok(SAFE));
            let (_, at) = fence.stop(1).unwrap();
            let desktop = TimedDesktop {
                delay_ms,
                changed,
                ..Default::default()
            };
            desktop
                .elapsed_ms
                .store(start_ms, std::sync::atomic::Ordering::Relaxed);
            let result = finalize_at(
                (1, &fence),
                &settings,
                &t,
                false,
                &desktop,
                |_| panic!("unexpected copy"),
                || {
                    at + Duration::from_millis(
                        desktop
                            .elapsed_ms
                            .load(std::sync::atomic::Ordering::Relaxed),
                    )
                },
            )
            .unwrap();
            assert_eq!(desktop.enters.get(), u32::from(sent));
            assert_eq!(
                desktop
                    .elapsed_ms
                    .load(std::sync::atomic::Ordering::Relaxed),
                start_ms + delay_ms
            );
            let expected = if sent {
                "已插入 5 字并按回车"
            } else {
                "已插入 5 字"
            };
            assert_eq!(result.status, expected);
            assert_eq!(result.face, Face::Terminal(Tone::Done, expected.into()));
        }
    }

    #[test]
    fn partial_capsule_and_tray_report_only_successful_copy() {
        let settings = Config {
            auto_send: true,
            copy_full_text: true,
            ..Default::default()
        }
        .snapshot(false, false);
        for copied in [true, false] {
            let (tx, _rx, fence) = channel();
            tx.emit(Event::Toggle);
            let mut t = Transcript::default();
            t.record("成功", Ok(SAFE));
            t.record("保留", Err(Reason::Changed));
            fence.capture_stop(1, || Ok(SAFE));
            let desktop = TimedDesktop::default();
            let result = finalize(1, &fence, &settings, &t, false, &desktop, |s| {
                assert_eq!(s, "成功保留");
                copied
            })
            .unwrap();
            assert_eq!(desktop.enters.get(), 0);
            assert_eq!(result.status.contains("全文已复制"), copied);
            let suffix = if copied { " · 全文已复制" } else { "" };
            assert_eq!(
                result.face,
                Face::Terminal(
                    Tone::Partial,
                    format!("已插入 2 字 · 1 段请查看听写卡片{suffix}")
                )
            );
        }
    }
    #[test]
    fn stop_empty_segment_enter_and_last_check_each_veto_copy() {
        struct Probe {
            current: Bound,
            enter_result: Bound,
        }
        impl Desktop for Probe {
            fn target(&self) -> Bound {
                self.current
            }
            fn insert(&self, _: Bound, _: &str) -> Bound {
                unreachable!()
            }
            fn enter(&self, _: Bound) -> Bound {
                self.enter_result
            }
        }
        let safe = Ok(Target {
            pid: 1,
            window: 2,
            focus: 3,
        });
        for reason in [Reason::Unknown, Reason::Elevated, Reason::Secure] {
            for auto_send in [true, false] {
                let settings = Config {
                    auto_send,
                    ..Default::default()
                }
                .snapshot(false, false);
                for (stop, empty, current, enter) in [
                    (Err(reason), safe, safe, safe),
                    (safe, Err(reason), safe, safe),
                    (safe, safe, Err(reason), safe),
                    (safe, safe, safe, Err(reason)),
                    (safe, safe, safe, safe),
                ] {
                    let (tx, _rx, f) = channel();
                    tx.emit(Event::Toggle);
                    let mut t = Transcript::default();
                    t.record("先前普通段", safe);
                    t.observe(empty);
                    f.capture_stop(1, || stop);
                    let mut writes = 0;
                    let Completion { status, .. } = finalize(
                        1,
                        &f,
                        &settings,
                        &t,
                        false,
                        &Probe {
                            current,
                            enter_result: enter,
                        },
                        |_| {
                            writes += 1;
                            true
                        },
                    )
                    .unwrap();
                    let allowed = stop == safe
                        && empty == safe
                        && current == safe
                        && (!auto_send || enter == safe);
                    assert_eq!(writes, usize::from(allowed));
                    assert_eq!(status.contains("全文已复制"), allowed);
                }
            }
        }
    }
    #[test]
    fn private_target_vetoes_even_an_earlier_safe_clipboard_write() {
        let settings = Config::default().snapshot(false, false);
        for reason in [Reason::Secure, Reason::Elevated, Reason::Unknown] {
            let (tx, _rx, fence) = channel();
            tx.emit(Event::Toggle);
            let mock = Mock(tx);
            let mut t = Transcript::default();
            t.record("普通段", mock.target());
            t.record("隐私段", Err(reason));
            let Completion { status, .. } =
                finalize(1, &fence, &settings, &t, false, &mock, |_| {
                    panic!("silent write")
                })
                .unwrap();
            assert!(!status.contains("全文已复制"));
        }
    }
    #[test]
    fn automatic_focus_query_overlapping_stop_never_delivers() {
        use lingnan_core::insertion::check;
        use lingnan_platform::capture::Chunk;
        let settings = Config {
            auto_send: true,
            ..Default::default()
        }
        .snapshot(false, false);
        for stop_first in [false, true] {
            for observed in [
                Err(Reason::Secure),
                Err(Reason::Unknown),
                Ok(Target {
                    pid: 2,
                    focus: 2,
                    window: 2,
                }),
            ] {
                let (tx, _rx, f) = channel();
                tx.emit(Event::Toggle);
                let mock = Mock(tx);
                let b = mock.target();
                let (start, wait) = std::sync::mpsc::channel();
                let (release, gate) = std::sync::mpsc::channel();
                let (finished, proceed) = std::sync::mpsc::channel();
                let other = f.clone();
                let stop = std::thread::spawn(move || {
                    wait.recv_timeout(Duration::from_secs(2)).unwrap();
                    other.capture_stop(1, || {
                        if !stop_first {
                            release.send(()).unwrap();
                            proceed.recv_timeout(Duration::from_secs(2)).unwrap();
                        }
                        b
                    });
                    if stop_first {
                        release.send(()).unwrap()
                    }
                });
                let (audio, mut rx) = tokio::sync::mpsc::channel(4);
                let mut pipe = lingnan_core::vad::Pipeline::new(settings.clone(), None);
                let chunk = Chunk {
                    samples: [vec![0.1; 16000], vec![0.; 32000]].concat(),
                    at: Instant::now(),
                    end: None,
                    backlog: 0,
                };
                crate::sound::feed(&mut pipe, chunk, &audio, || {
                    f.binding(1, || {
                        start.send(()).unwrap();
                        gate.recv_timeout(Duration::from_secs(2)).unwrap();
                        observed
                    })
                })
                .unwrap();
                if !stop_first {
                    finished.send(()).unwrap()
                }
                stop.join().unwrap();
                let Audio::Segment(_, bound, false) = rx.try_recv().unwrap().unwrap() else {
                    panic!()
                };
                assert_eq!(
                    bound,
                    if observed == Err(Reason::Secure) {
                        observed
                    } else {
                        Err(Reason::Unknown)
                    }
                );
                let mut transcript = Transcript::default();
                assert!(transcript.record("sample", check(bound, b)).is_some());
                assert_eq!(transcript.inserted, 0);
                finalize(1, &f, &settings, &transcript, false, &mock, |_| {
                    panic!("no automatic copy")
                })
                .unwrap();
            }
        }
    }
    #[test]
    fn cancel_during_final_insert_and_failure_after_success() {
        let settings = Config {
            auto_send: true,
            ..Default::default()
        }
        .snapshot(false, false);
        for failed in [false, true] {
            let (tx, _rx, fence) = channel();
            tx.emit(Event::Toggle);
            let mock = Mock(tx);
            let mut t = Transcript::default();
            let bound = if failed {
                mock.target()
            } else {
                mock.insert(mock.target(), "text")
            };
            t.record("text", bound);
            let result = finalize(1, &fence, &settings, &t, failed, &mock, |_| {
                panic!("clipboard write")
            });
            if failed {
                let msg = result.unwrap().status;
                assert!(msg.contains("不完整") && !msg.contains("全文已复制"))
            } else {
                assert!(result.is_none())
            }
        }
    }
    #[test]
    fn cancellation_in_native_preflight_vetoes_commit() {
        struct Preflight(Events);
        impl Desktop for Preflight {
            fn target(&self) -> Bound {
                unreachable!()
            }
            fn insert(&self, _: Bound, _: &str) -> Bound {
                unreachable!()
            }
            fn enter(&self, _: Bound) -> Bound {
                panic!("unexpected enter")
            }
            fn guarded(
                &self,
                _: Bound,
                _: Option<&str>,
                valid: &(dyn Fn() -> bool + Sync),
            ) -> Bound {
                self.0.emit(Event::Cancel);
                assert!(!valid());
                Err(Reason::Unknown)
            }
        }
        let (tx, _rx, fence) = channel();
        tx.emit(Event::Toggle);
        let settings = Config {
            auto_send: true,
            ..Default::default()
        }
        .snapshot(false, false);
        let mut transcript = Transcript::default();
        transcript.record(
            "ok",
            Ok(Target {
                pid: 1,
                window: 1,
                focus: 1,
            }),
        );
        fence.capture_stop(1, || Ok(transcript.last.unwrap()));
        assert!(
            finalize(
                1,
                &fence,
                &settings,
                &transcript,
                false,
                &Preflight(tx),
                |_| panic!("unexpected copy")
            )
            .is_none()
        );
    }
    #[tokio::test]
    async fn uncertain_readback_keeps_text_and_seals_late_native_work() {
        struct Readback(Reason, Option<std::sync::mpsc::Sender<bool>>);
        impl Desktop for Readback {
            fn target(&self) -> Bound {
                unreachable!()
            }
            fn insert(&self, _: Bound, _: &str) -> Bound {
                panic!("duplicate")
            }
            fn enter(&self, _: Bound) -> Bound {
                panic!("send")
            }
            fn deliver(&self, _: Bound, _: &str, valid: &(dyn Fn() -> bool + Sync)) -> Attempt {
                if let Some(reply) = &self.1 {
                    std::thread::sleep(Duration::from_millis(2100));
                    reply.send(valid()).unwrap();
                }
                Attempt {
                    dispatched: true,
                    result: Err(self.0),
                }
            }
        }
        let settings = Config {
            auto_send: true,
            ..Default::default()
        }
        .snapshot(false, false);
        for (reason, late) in [
            (Reason::Secure, false),
            (Reason::Unknown, false),
            (Reason::Changed, false),
            (Reason::Changed, true),
        ] {
            let (tx, _rx, f) = channel();
            tx.emit(Event::Toggle);
            let target = Ok(Target {
                pid: 1,
                focus: 1,
                window: 1,
            });
            let mut transcript = Transcript::default();
            let (notify, observed) = std::sync::mpsc::channel();
            let result = insert(
                Readback(reason, late.then_some(notify)),
                target,
                "全文",
                f.clone(),
                1,
            )
            .await;
            if late {
                assert!(!observed.recv_timeout(Duration::from_secs(1)).unwrap());
            }
            let card = transcript.record_attempt("全文", result).unwrap();
            assert!(card.possible_prefix && card.message().contains("部分"));
            assert_eq!(card.reason, if late { Reason::Unknown } else { reason });
            assert_eq!(card.text, "全文");
            assert!(transcript.clipboard(true, false).is_none());
            let Completion { status, .. } = finalize(
                1,
                &f,
                &settings,
                &transcript,
                true,
                &Readback(reason, None),
                |_| panic!("copy"),
            )
            .unwrap();
            assert!(status.contains("未自动按回车"));
        }
    }
    #[tokio::test]
    async fn gap_invalidates_http_even_before_reader_polls() {
        let (events, _rx, f) = channel();
        events.emit(Event::Toggle);
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api = Asr::new(&format!("http://{}", server.local_addr().unwrap()), None).unwrap();
        let job = Job::new(
            Key {
                session: 1,
                number: 0,
            },
            (vec![1; 44], Err(Reason::Unknown), Source::Automatic),
        );
        let mut tasks = JoinSet::new();
        dispatch(
            &mut tasks,
            &api,
            &Config::default().snapshot(false, false),
            job,
            &f,
        );
        let (socket, _) = tokio::time::timeout(Duration::from_secs(2), server.accept())
            .await
            .unwrap()
            .unwrap();
        f.interrupt(1, "采集断流");
        let _ =
            socket.try_write(b"HTTP/1.1 200 OK\r\nContent-Length: 15\r\n\r\n{\"text\":\"late\"}");
        let (_, reply) = tokio::time::timeout(Duration::from_secs(1), tasks.join_next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(reply, Err(Failure::Invalid));
        assert!(!f.commit(1));
    }
    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn audio_error_recovers_transcribed_segments_once_but_cancel_discards() {
        fn mock(
            id: u64,
            f: Fence,
            _: Settings,
            uid: Option<String>,
            _: bool,
        ) -> Receiver<Result<Audio>> {
            let (tx, rx) = tokio::sync::mpsc::channel(4);
            tokio::spawn(async move {
                tx.send(Ok(Audio::Ready("mock".into()))).await.unwrap();
                for _ in 0..2 {
                    tx.send(Ok(Audio::Segment(vec![0; 44], Err(Reason::Unknown), false)))
                        .await
                        .unwrap();
                }
                tokio::time::sleep(Duration::from_millis(600)).await;
                if uid.is_some() {
                    f.cancel(id)
                }
                let _ = tx.send(Err(anyhow::anyhow!("音频断流"))).await;
            });
            rx
        }
        for cancel in [false, true] {
            let (events, mut rx, fence) = channel();
            let _tray = events.attach(lingnan_platform::desktop::Surface::Tray);
            let mut ui = Ui {
                gui: None,
                capture: mock,
                recover_local: false,
                fence: fence.clone(),
                stdout: false,
                tray: tokio::sync::watch::channel(Default::default()).0,
                status: tokio::sync::watch::channel(String::new()).0,
                clipboard: Clipboard::default(),
                cards: Cards::default(),
            };
            let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let api = Asr::new(&format!("http://{}", server.local_addr().unwrap()), None).unwrap();
            let reply = tokio::spawn(async move {
                for _ in 0..2 {
                    use tokio::io::{AsyncReadExt, AsyncWriteExt};
                    let (mut socket, _) = server.accept().await.unwrap();
                    let mut buf = [0; 32768];
                    let mut len = 0;
                    loop {
                        let n = socket.read(&mut buf[len..]).await.unwrap();
                        assert!(n > 0);
                        len += n;
                        if buf[..len].ends_with(b"--\r\n") {
                            break;
                        }
                    }
                    let json = r#"{"text":"测试。"}"#;
                    socket.write_all(format!("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{json}",json.len()).as_bytes()).await.unwrap();
                }
            });
            let cfg = Config {
                input_uid: cancel.then(|| "cancel".to_owned()),
                ..Default::default()
            };
            events.emit(Event::Toggle);
            let res = run((1, false), &cfg, &api, None, &mut ui, &mut rx, None).await;
            tokio::time::timeout(Duration::from_secs(1), reply)
                .await
                .unwrap()
                .unwrap();
            ui.cards.reopen(0);
            if cancel {
                assert!(ui.cards.batch.is_empty())
            } else {
                assert!(res.is_err());
                assert_eq!(ui.cards.batch.len(), 1);
                assert_eq!(ui.cards.batch[0].reason, Reason::Incomplete);
                assert_eq!(ui.cards.combined(), "测试。测试。");
            }
        }
    }
    #[tokio::test]
    async fn late_http_tail_joins_full_session_card_without_pasting() {
        fn mock(
            id: u64,
            f: Fence,
            _: Settings,
            _: Option<String>,
            _: bool,
        ) -> Receiver<Result<Audio>> {
            let (tx, rx) = tokio::sync::mpsc::channel(4);
            f.capture_stop(id, || Ok(SAFE));
            for last in [false, true] {
                tx.try_send(Ok(Audio::Segment(vec![u8::from(last); 44], Ok(SAFE), last)))
                    .ok()
                    .unwrap();
            }
            tx.try_send(Ok(Audio::Done(0))).ok().unwrap();
            rx
        }
        let (events, mut rx, fence) = channel();
        let _lease = events.attach(lingnan_platform::desktop::Surface::ControlWindow);
        let mut ui = Ui {
            gui: None,
            capture: mock,
            recover_local: false,
            fence,
            tray: tokio::sync::watch::channel(Default::default()).0,
            status: tokio::sync::watch::channel(String::new()).0,
            clipboard: Clipboard::default(),
            stdout: false,
            cards: Cards::default(),
        };
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api = Asr::new(&format!("http://{}", server.local_addr().unwrap()), None).unwrap();
        events.emit(Event::Toggle);
        // Both replies arrive after the insert window, in reverse order.
        let responder = async {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let mut sockets = vec![];
            for _ in 0..2 {
                let (mut socket, _) = server.accept().await.unwrap();
                let mut data = vec![];
                while !data.ends_with(b"--\r\n") {
                    assert!(socket.read_buf(&mut data).await.unwrap() > 0);
                }
                sockets.push((data.windows(44).any(|w| w == [1; 44]), socket));
            }
            sockets.sort_by_key(|(tail, _)| !tail);
            tokio::time::sleep(AUTO_INSERT_WINDOW + Duration::from_millis(100)).await;
            for (tail, mut socket) in sockets {
                let body = if tail {
                    r#"{"text":"尾段。"}"#
                } else {
                    r#"{"text":"首段。"}"#
                };
                socket.write_all(format!("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",body.len()).as_bytes()).await.unwrap();
            }
        };
        let cfg = Config::default();
        let work = run((1, false), &cfg, &api, None, &mut ui, &mut rx, None);
        let (result, ()) = tokio::time::timeout(Duration::from_secs(22), async {
            tokio::join!(work, responder)
        })
        .await
        .unwrap();
        assert!(!result.unwrap());
        ui.cards.reopen(0);
        assert_eq!(ui.cards.batch.len(), 1);
        assert_eq!(ui.cards.combined(), "首段。尾段。");
        assert_eq!(ui.cards.batch[0].reason, Reason::Late);
        assert!(!ui.cards.batch[0].possible_prefix);
    }

    #[tokio::test]
    async fn hanging_tail_expires_and_next_session_starts() {
        fn mock(
            id: u64,
            f: Fence,
            _: Settings,
            _: Option<String>,
            _: bool,
        ) -> Receiver<Result<Audio>> {
            let (tx, rx) = tokio::sync::mpsc::channel(4);
            f.capture_stop(id, || Err(Reason::Unknown));
            tx.try_send(Ok(Audio::Segment(vec![0; 44], Err(Reason::Unknown), true)))
                .ok()
                .unwrap();
            tx.try_send(Ok(Audio::Done(0))).ok().unwrap();
            rx
        }
        let (events, mut rx, fence) = channel();
        let mut ui = Ui {
            gui: None,
            capture: mock,
            recover_local: false,
            fence: fence.clone(),
            tray: tokio::sync::watch::channel(Default::default()).0,
            status: tokio::sync::watch::channel(String::new()).0,
            clipboard: Clipboard::default(),
            stdout: true,
            cards: Cards::default(),
        };
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api = Asr::new(&format!("http://{}", server.local_addr().unwrap()), None).unwrap();
        events.emit(Event::Toggle);
        let cfg = Config::default();
        let start = Instant::now();
        let test = async {
            let work = run((1, false), &cfg, &api, None, &mut ui, &mut rx, Some(1));
            let (res, connection) = tokio::join!(work, server.accept());
            connection.unwrap();
            assert!(res.is_err());
            assert!(start.elapsed() >= Duration::from_secs(19));
            assert!(
                tokio::time::timeout(Duration::from_millis(100), server.accept())
                    .await
                    .is_err()
            );
            events.emit(Event::Toggle);
            assert!(matches!(rx.recv().await, Some(Event::Start(2, false))));
        };
        tokio::time::timeout(Duration::from_secs(23), test)
            .await
            .unwrap();
    }
    #[tokio::test]
    async fn retry_reaches_only_authorized_listener_at_watchdog_tick() {
        let local = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let backup = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api = |l: &tokio::net::TcpListener| {
            Asr::new(&format!("http://{}", l.local_addr().unwrap()), None).unwrap()
        };
        let a = api(&local);
        let b = api(&backup);
        let (tx, _rx, fence) = channel();
        tx.emit(Event::Toggle);
        for authorized in [true, false] {
            let mut s = Session::new(1, authorized);
            s.phase = Phase::Listening;
            let mut next = 12000;
            s.speech(9000);
            let mut retries = VecDeque::new();
            let job = Job::new(
                Key {
                    session: 1,
                    number: 0,
                },
                (vec![0; 44], Err(Reason::Unknown), Source::Automatic),
            );
            assert!(job.retry(9000, Mode::Standard, &mut retries));
            assert!(retries[0].due(9800) && schedule(9800, &mut next, &mut s).is_none());
            let tick = schedule(12000, &mut next, &mut s).unwrap();
            let mut requests = JoinSet::new();
            dispatch(
                &mut requests,
                endpoint(&a, authorized.then_some(&b), tick.retry_fallback),
                &Config::default().snapshot(false, false),
                retries.pop_front().unwrap(),
                &fence,
            );
            let remote = tokio::select! {
                Ok(_)=local.accept()=>false,
                Ok(_)=backup.accept()=>true,
                _=tokio::time::sleep(Duration::from_secs(2))=>panic!("retry never dispatched")
            };
            assert_eq!(remote, authorized);
            requests.shutdown().await;
        }
    }
    #[test]
    fn clock_orders_stall_retry_and_regular_failover() {
        let mut s = Session::new(1, true);
        s.phase = Phase::Listening;
        let mut next = 4000;
        assert!(schedule(4000, &mut next, &mut s).unwrap().pump);
        schedule(8000, &mut next, &mut s);
        s.speech(9000);
        assert!(schedule(9800, &mut next, &mut s).is_none());
        let t = schedule(12000, &mut next, &mut s).unwrap();
        assert!(t.retry_fallback && t.pump);
        assert!(schedule(12001, &mut next, &mut s).is_none());
    }
}

#[cfg(test)]
mod refinement_tests;

#[cfg(test)]
fn in_fixture_process(name: &str) -> bool {
    // Isolate environment precedence without mutating the test runner's environment.
    if std::env::var_os("VOICE2TEXT_TEST_REFINE").is_none() {
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", name])
            .env("VOICE2TEXT_TEST_REFINE", "1")
            .env("LLM_API_KEY", "fixture")
            .status()
            .unwrap();
        assert!(status.success());
        return false;
    }
    true
}

#[tokio::test]
async fn polish_after_cleanup_respects_switch_and_cancellation() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    if !in_fixture_process("live::polish_after_cleanup_respects_switch_and_cancellation") {
        return;
    }
    fn mock(
        id: u64,
        fence: Fence,
        _: Settings,
        _: Option<String>,
        _: bool,
    ) -> Receiver<Result<Audio>> {
        let (tx, rx) = tokio::sync::mpsc::channel(2);
        fence.capture_stop(id, || Err(Reason::Secure));
        tx.try_send(Ok(Audio::Segment(vec![0; 44], Err(Reason::Secure), true)))
            .ok()
            .unwrap();
        tx.try_send(Ok(Audio::Done(0))).ok().unwrap();
        rx
    }
    for (enabled, cancel) in [(false, false), (true, false), (true, true)] {
        let (events, mut rx, fence) = lingnan_platform::desktop::channel();
        let _lease = events.attach(lingnan_platform::desktop::Surface::ControlWindow);
        let (status, mut messages) = tokio::sync::watch::channel(String::new());
        let mut ui = Ui {
            gui: None,
            capture: mock,
            recover_local: false,
            fence,
            tray: tokio::sync::watch::channel(Default::default()).0,
            status,
            clipboard: Clipboard::default(),
            stdout: false,
            cards: Cards::default(),
        };
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", server.local_addr().unwrap());
        let api = Asr::new(&url, None).unwrap();
        let cfg = Config {
            auto_polish: enabled,
            llm_base_url: url,
            llm_model: "test".into(),
            llm_credential: Some("invalid-reference".into()),
            copy_full_text: false,
            ..Default::default()
        };
        events.emit(Event::Toggle);
        let responder = async {
            let (mut asr, _) = server.accept().await.unwrap();
            let mut bytes = vec![];
            while !bytes.ends_with(b"--\r\n") {
                assert!(asr.read_buf(&mut bytes).await.unwrap() > 0);
            }
            let body = r#"{"text":"嗯，今天下午三点开会"}"#;
            asr.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            )
            .await
            .unwrap();
            if !enabled {
                return;
            }
            let (mut socket, _) = server.accept().await.unwrap();
            bytes.clear();
            while !bytes.ends_with(b"}") {
                assert!(socket.read_buf(&mut bytes).await.unwrap() > 0);
            }
            let request = String::from_utf8(bytes).unwrap();
            assert!(
                request
                    .to_ascii_lowercase()
                    .contains("authorization: bearer fixture")
            );
            assert!(request.contains("今天下午三点开会") && !request.contains('嗯'));
            messages.wait_for(|s| s == "AI 润色中…").await.unwrap();
            if cancel {
                events.emit(Event::Cancel);
                let mut tail = [0; 1];
                assert!(matches!(socket.read(&mut tail).await, Ok(0) | Err(_)));
            } else {
                let body = r#"{"choices":[{"message":{"content":"今天下午三点开会。"}}]}"#;
                socket
                    .write_all(
                        format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
                            body.len()
                        )
                        .as_bytes(),
                    )
                    .await
                    .unwrap();
            }
        };
        let work = run((1, false), &cfg, &api, None, &mut ui, &mut rx, None);
        let (result, ()) = tokio::time::timeout(Duration::from_secs(4), async {
            tokio::join!(work, responder)
        })
        .await
        .unwrap();
        assert!(!result.unwrap());
        ui.cards.reopen(0);
        assert_eq!(
            ui.cards.combined(),
            if cancel {
                ""
            } else if enabled {
                "今天下午三点开会。"
            } else {
                "今天下午三点开会"
            }
        );
        if !enabled {
            assert!(
                tokio::time::timeout(Duration::from_millis(50), server.accept())
                    .await
                    .is_err()
            );
        }
    }
}
