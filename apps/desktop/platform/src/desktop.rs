use anyhow::Result;
use lingnan_core::insertion::{Bound, Reason, Target, check};
use std::time::Duration;

pub trait Desktop {
    fn delivery_timeout(&self) -> Duration {
        Duration::from_secs(2)
    }
    fn deliver(
        &self,
        bound: Bound,
        text: &str,
        valid: &(dyn Fn() -> bool + Sync),
    ) -> lingnan_core::insertion::Attempt {
        lingnan_core::insertion::Attempt {
            result: self.guarded(bound, Some(text), valid),
            dispatched: false,
        }
    }
    fn target(&self) -> Bound;
    fn insert(&self, bound: Bound, text: &str) -> Bound;
    fn enter(&self, bound: Bound) -> Bound;
    fn guarded(
        &self,
        bound: Bound,
        text: Option<&str>,
        valid: &(dyn Fn() -> bool + Sync),
    ) -> Bound {
        if !valid() {
            return Err(Reason::Unknown);
        }
        if let Some(t) = text {
            self.insert(bound, t)
        } else {
            self.enter(bound)
        }
    }
}
#[derive(Debug, Copy, Clone)]
pub enum Event {
    StartMeeting,
    StopMeeting,
    MeetingBusy,
    OpenMeetings,
    Toggle,
    Polish,
    Start(u64, bool),
    Wake,
    Cancel,
    Copy,
    Review,
    Settings(bool),
    HotkeySettings,
    LlmSettings,
    Template,
    Configure(crate::tray::Change),
    Previous,
    Next,
    Quit,
}

use std::{
    sync::{Arc, Mutex},
    time::Instant,
};
use tokio::sync::mpsc;
/// Each control surface owns one lease for its actual lifetime. A registered
/// toggle alone cannot deliver a fallback card.
#[derive(Clone, Copy)]
pub enum Surface {
    Terminal,
    Tray,
    Hotkey,
    Escape,
    CopyTerminal,
    ControlWindow,
    /// Lives for the Win32 message loop, even during Explorer outages.
    TrayPump,
}
#[derive(Default, Clone, Copy)]
pub struct Capabilities {
    pub stop: bool,
    pub cancel: bool,
    pub review: bool,
    pub copy: bool,
    pub recovering: bool,
    pub hotkey: bool,
    pub escape: bool,
}
impl Capabilities {
    pub fn ready(self) -> bool {
        self.stop && self.cancel && (self.review || self.copy)
    }
}
pub struct Lease(Fence, Surface, mpsc::WeakSender<Event>);
impl Drop for Lease {
    fn drop(&mut self) {
        let f = &self.0;
        let mut s = f.0.lock().unwrap();
        let before = s.capabilities().ready();
        s.users[self.1 as usize] -= 1;
        let pump_closed = matches!(self.1, Surface::TrayPump);
        if (!before && !pump_closed) || s.capabilities().ready() {
            return;
        }
        if s.active && !s.cancelled {
            s.fault = Some("无法查看听写结果，录音已停止");
            s.cancelled = true;
            f.1.notify_waiters();
        }
        drop(s);
        if let Some(tx) = self.2.upgrade() {
            let _ = tx.try_send(Event::Wake);
        }
    }
}
#[derive(Default)]
struct State {
    users: [usize; 7],
    generation: u64,
    meeting: Option<Fence>,
    active: bool,
    cancelled: bool,
    quit: bool,
    silent: bool,
    locked: bool,
    cutoff: Option<Instant>,
    recovery_end: Option<Instant>,
    fault: Option<&'static str>,
    stop: Option<(Bound, Instant)>,
}
impl State {
    fn capabilities(&self) -> Capabilities {
        let attached = |kind: Surface| self.users[kind as usize] > 0;
        let terminal = attached(Surface::Terminal);
        let window = attached(Surface::ControlWindow);
        let manual =
            terminal || window || attached(Surface::Tray) || attached(Surface::CopyTerminal);
        Capabilities {
            stop: manual || attached(Surface::Hotkey),
            cancel: manual || attached(Surface::Escape),
            review: terminal || window,
            copy: manual,
            recovering: !manual && attached(Surface::TrayPump),
            hotkey: attached(Surface::Hotkey),
            escape: attached(Surface::Escape),
        }
    }
}
/// One control epoch per admitted start. Cancel and stop are level-triggered:
/// the bounded queue only wakes the reader, it does not own these transitions.
#[derive(Default, Clone)]
pub struct Fence(Arc<Mutex<State>>, Arc<tokio::sync::Notify>);
impl Fence {
    // Admission shares the hotkey lock. A rejected chord must never start a
    // dictation epoch or capture a paste target, even during meeting startup.
    pub fn begin_meeting(&self) -> Option<Fence> {
        let mut s = self.0.lock().unwrap();
        if s.active || s.meeting.is_some() || s.quit {
            return None;
        }
        // Keep the recording cutoff independent of prior dictation jobs.
        let mic = Fence::default();
        s.meeting = Some(mic.clone());
        Some(mic)
    }
    pub fn end_meeting(&self) {
        self.0.lock().unwrap().meeting = None;
    }
    pub fn meeting_control(&self) -> bool {
        let s = self.0.lock().unwrap();
        s.users[Surface::Tray as usize] > 0 || s.users[Surface::ControlWindow as usize] > 0
    }
    pub fn capabilities(&self) -> Capabilities {
        self.0.lock().unwrap().capabilities()
    }
    pub fn active(&self) -> Option<u64> {
        let s = self.0.lock().unwrap();
        s.active.then_some(s.generation)
    }
    pub async fn invalidated(&self, id: u64) {
        loop {
            let change = self.1.notified();
            if !self.valid(id) {
                return;
            }
            change.await;
        }
    }
    /// Wake pending optional work as soon as the sampling cutoff is published,
    /// even while the native stop target is still resolving.
    pub async fn stopped(&self, id: u64) -> Option<Instant> {
        loop {
            let change = self.1.notified();
            if !self.valid(id) {
                return None;
            }
            if let Some((_, at)) = self.stop(id) {
                return Some(at);
            }
            change.await;
        }
    }
    pub fn valid(&self, id: u64) -> bool {
        let s = self.0.lock().unwrap();
        s.active && s.generation == id && !s.cancelled && !s.quit
    }
    pub fn locked(&self, id: u64) -> bool {
        let s = self.0.lock().unwrap();
        s.generation == id && s.locked
    }
    pub fn silent(&self, id: u64) -> bool {
        let s = self.0.lock().unwrap();
        s.generation == id && s.silent
    }
    pub fn quitting(&self) -> bool {
        self.0.lock().unwrap().quit
    }
    pub fn stop(&self, id: u64) -> Option<(Bound, Instant)> {
        let s = self.0.lock().unwrap();
        if s.generation != id {
            return None;
        }
        s.stop
            .or_else(|| s.cutoff.map(|t| (Err(Reason::Unknown), t)))
    }
    /// Called only after capture was stopped. The target may still be
    /// resolving on the event thread, while the sampling cutoff is final.
    pub fn tail_target(&self, id: u64) -> Bound {
        loop {
            {
                let s = self.0.lock().unwrap();
                if s.generation != id || s.cancelled || !s.active {
                    return Err(Reason::Unknown);
                }
                if let Some((bound, _)) = s.stop {
                    return bound;
                }
                if s.cutoff
                    .is_none_or(|at| at.elapsed() >= Duration::from_millis(150))
                {
                    return Err(Reason::Unknown);
                }
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    pub fn capture_stop(&self, id: u64, capture: impl FnOnce() -> Bound) {
        let at = {
            let mut s = self.0.lock().unwrap();
            if !s.active || s.generation != id || s.cutoff.is_some() || s.stop.is_some() {
                return;
            }
            // Publish the immutable sampling boundary before native focus I/O.
            let at = Instant::now();
            s.cutoff = Some(at);
            at
        };
        self.1.notify_waiters();
        let target = capture();
        self.request_stop(
            id,
            if at.elapsed() > Duration::from_millis(150) {
                Err(Reason::Unknown)
            } else {
                target
            },
            at,
        );
    }
    /// Only manual drain may use the stop snapshot. An automatic lookup
    /// overlapping stop cannot prove its original focus, even if HWNDs match.
    pub fn binding(&self, id: u64, lookup: impl FnOnce() -> Bound) -> Bound {
        if !self.valid(id) || self.stop(id).is_some() {
            return Err(Reason::Unknown);
        }
        let current = lookup();
        let s = self.0.lock().unwrap();
        if current == Err(Reason::Secure) {
            return current;
        }
        if s.generation != id || !s.active || s.cancelled || s.cutoff.is_some() {
            Err(Reason::Unknown)
        } else {
            current
        }
    }
    /// The retiring stream owns the clock until a continuous replacement
    /// callback is confirmed. In particular, opening a device never resets it.
    pub fn begin_recovery(&self, id: u64, end: Instant) {
        let mut s = self.0.lock().unwrap();
        if s.active && s.generation == id && !s.cancelled {
            s.recovery_end = Some(end);
        }
    }
    /// Called by the independent control loop even while device open blocks.
    pub fn watch_recovery(&self, id: u64) {
        self.watch_recovery_at(id, Instant::now())
    }
    fn watch_recovery_at(&self, id: u64, now: Instant) {
        let mut s = self.0.lock().unwrap();
        if s.active
            && s.generation == id
            && !s.cancelled
            && let Some(end) = s.recovery_end
            && s.cutoff.map_or_else(
                || now.saturating_duration_since(end) >= Duration::from_millis(1800),
                |at| !crate::capture::continuous(end, at),
            )
        {
            s.fault = Some("录音不完整，切换输入设备超时，请重新开始");
            s.cancelled = true;
            self.1.notify_waiters();
        }
    }
    /// Without a new callback the only permissible endpoint is the immutable
    /// stop time, never device open time or the timestamp of an empty drain.
    pub fn finish_recovery(&self, id: u64, first: Option<Instant>) -> Result<()> {
        let mut s = self.0.lock().unwrap();
        anyhow::ensure!(s.active && s.generation == id && !s.cancelled, "会话已结束");
        let end = s.recovery_end.take();
        // Stop won the race with confirmation: an unverified queued callback
        // must not retroactively authorize a tail across a gap.
        if !end.is_some_and(|at| {
            let near = |next| crate::capture::continuous(at, next);
            first.or(s.cutoff).is_some_and(near) && s.cutoff.is_none_or(near)
        }) {
            let message = "录音不完整，切换设备时音频断裂，请重新开始";
            s.fault = Some(message);
            s.cancelled = true;
            self.1.notify_waiters();
            anyhow::bail!(message);
        }
        Ok(())
    }
    pub fn interrupt(&self, id: u64, message: &'static str) {
        let mut s = self.0.lock().unwrap();
        if s.active && s.generation == id && !s.cancelled {
            s.fault = Some(message);
            s.cancelled = true;
            self.1.notify_waiters();
        }
    }
    pub fn fault(&self, id: u64) -> Option<&'static str> {
        let s = self.0.lock().unwrap();
        if s.generation == id { s.fault } else { None }
    }
    fn request_stop(&self, id: u64, target: Bound, at: Instant) {
        let mut s = self.0.lock().unwrap();
        if s.active && s.generation == id && s.cutoff == Some(at) && s.stop.is_none() {
            s.stop = Some((target, at))
        }
    }
    pub fn cancel(&self, id: u64) {
        let mut s = self.0.lock().unwrap();
        if s.generation == id {
            s.cancelled = true;
            self.1.notify_waiters()
        }
    }
    pub fn still_committed(&self, id: u64) -> bool {
        let s = self.0.lock().unwrap();
        !s.active && s.generation == id && !s.cancelled && !s.quit
    }
    /// Single linearization point shared with cancel. No native call under lock.
    pub fn commit(&self, id: u64) -> bool {
        let mut s = self.0.lock().unwrap();
        if !s.active || s.generation != id {
            return false;
        }
        s.active = false;
        self.1.notify_waiters();
        !s.cancelled && !s.quit
    }
}
#[derive(Clone)]
pub struct Events {
    tx: mpsc::Sender<Event>,
    fence: Fence,
    _owners: Arc<Owners>,
    #[cfg(target_os = "linux")]
    pub(crate) portal_key: Arc<Mutex<Option<String>>>,
}
struct Owners(Fence);
impl Drop for Owners {
    fn drop(&mut self) {
        if let Some(id) = self.0.active() {
            self.0.cancel(id)
        }
    }
}
pub fn channel() -> (Events, mpsc::Receiver<Event>, Fence) {
    let (tx, rx) = mpsc::channel(32);
    let fence = Fence::default();
    (
        Events {
            tx,
            fence: fence.clone(),
            #[cfg(target_os = "linux")]
            portal_key: Default::default(),
            _owners: Arc::new(Owners(fence.clone())),
        },
        rx,
        fence,
    )
}
impl Events {
    #[cfg(target_os = "linux")]
    pub(crate) fn keys(&self, key: char, wayland: bool) -> (Option<String>, bool) {
        let caps = self.fence.capabilities();
        let hint = caps.hotkey.then(|| {
            if wayland {
                self.portal_key
                    .lock()
                    .unwrap()
                    .clone()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| "以系统设置为准".into())
            } else {
                format!("Ctrl+Shift+{key}")
            }
        });
        (hint, caps.escape)
    }
    pub fn valid(&self, id: u64) -> bool {
        self.fence.valid(id)
    }
    pub fn attach(&self, kind: Surface) -> Lease {
        self.fence.0.lock().unwrap().users[kind as usize] += 1;
        Lease(self.fence.clone(), kind, self.tx.downgrade())
    }
    pub fn is_closed(&self) -> bool {
        self.tx.is_closed()
    }
    pub async fn closed(&self) {
        self.tx.closed().await
    }
    pub fn active(&self) -> Option<u64> {
        self.fence.active()
    }
    pub fn chord(&self, id: u64) {
        let mut s = self.fence.0.lock().unwrap();
        if s.generation == id {
            s.silent = true;
            s.cancelled = true;
            self.fence.1.notify_waiters()
        }
        let _ = self.tx.try_send(Event::Wake);
    }
    pub fn lock(&self, id: u64) {
        let mut s = self.fence.0.lock().unwrap();
        if s.generation == id {
            s.locked = true
        }
    }
    pub fn release(&self, id: u64) {
        if self.active() == Some(id) {
            self.fence.capture_stop(id, || crate::Native.target());
            let _ = self.tx.try_send(Event::Wake);
        }
    }
    pub fn emit(&self, event: Event) {
        self.emit_with(event, || crate::Native.target())
    }
    fn emit_with(&self, event: Event, target: impl FnOnce() -> Bound) {
        let wake = match event {
            Event::StopMeeting => {
                let s = self.fence.0.lock().unwrap();
                let Some(mic) = &s.meeting else { return };
                // Stop even when the event queue is full. Mic::read/stop
                // trim late buffers using this same immutable boundary.
                mic.0
                    .lock()
                    .unwrap()
                    .cutoff
                    .get_or_insert_with(Instant::now);
                event
            }
            Event::Cancel | Event::Quit => {
                let mut s = self.fence.0.lock().unwrap();
                s.quit |= matches!(event, Event::Quit);
                self.fence.1.notify_waiters();
                s.cancelled = true;
                if s.active { Event::Wake } else { event }
            }
            Event::Toggle | Event::Polish => {
                let mut s = self.fence.0.lock().unwrap();
                if s.quit || s.capabilities().recovering {
                    return;
                }
                if s.meeting.is_some() {
                    let _ = self.tx.try_send(Event::MeetingBusy);
                    return;
                }
                if !s.active {
                    let id = s.generation + 1;
                    if self
                        .tx
                        .try_send(Event::Start(id, matches!(event, Event::Polish)))
                        .is_ok()
                    {
                        *s = State {
                            users: s.users,
                            generation: id,
                            active: true,
                            ..State::default()
                        }
                    }
                    return;
                }
                if s.stop.is_some() || matches!(event, Event::Polish) {
                    return;
                }
                let id = s.generation;
                drop(s);
                self.fence.capture_stop(id, target);
                Event::Wake
            }
            other => other,
        };
        let _ = self.tx.try_send(wake);
    }
}
#[test]
fn meeting_and_dictation_admission_are_mutually_exclusive() {
    let (tx, mut rx, fence) = channel();
    let window = tx.attach(Surface::ControlWindow);
    assert!(fence.meeting_control());
    let mic = fence.begin_meeting().unwrap();
    assert!(fence.begin_meeting().is_none());
    for cmd in [Event::Toggle, Event::Polish] {
        tx.emit_with(cmd, || panic!("must not capture a target"));
        assert!(matches!(rx.try_recv(), Ok(Event::MeetingBusy)));
        assert!(fence.active().is_none());
    }
    for _ in 0..40 {
        tx.emit(Event::MeetingBusy);
    }
    tx.emit(Event::StopMeeting);
    let cutoff = mic.stop(0).unwrap().1;
    tx.emit(Event::StopMeeting);
    assert_eq!(mic.stop(0).unwrap().1, cutoff);
    while rx.try_recv().is_ok() {}
    fence.end_meeting();
    tx.emit(Event::Toggle);
    assert!(matches!(rx.try_recv(), Ok(Event::Start(1, false))));
    assert!(fence.begin_meeting().is_none());
    drop(window);
    assert!(!fence.meeting_control());
}

#[test]
fn window_without_tray_or_terminal_supplies_controls_and_card_review() {
    let (tx, mut rx, fence) = channel();
    assert!(!fence.capabilities().ready());
    let window = tx.attach(Surface::ControlWindow);
    assert!(fence.capabilities().ready() && fence.capabilities().review);
    tx.emit(Event::Review);
    assert!(matches!(rx.try_recv(), Ok(Event::Review)));
    tx.emit(Event::Toggle);
    assert!(fence.valid(1));
    drop(window);
    assert!(!fence.capabilities().ready() && !fence.valid(1));
}

#[test]
fn stop_snapshot_and_cancel_survive_full_queue() {
    let (tx, mut rx, f) = channel();
    tx.emit(Event::Toggle);
    let id = tx.active().unwrap();
    for _ in 0..40 {
        tx.emit(Event::Next)
    }
    let a = Target {
        pid: 1,
        window: 2,
        focus: 3,
    };
    let b = Target { focus: 4, ..a };
    tx.emit_with(Event::Toggle, || {
        assert_eq!(f.binding(id, || Ok(b)), Err(Reason::Unknown));
        Ok(a)
    });
    assert_eq!(f.binding(id, || Ok(b)), Err(Reason::Unknown));
    let (bound, _) = f.stop(id).unwrap();
    for _ in 0..3 {
        assert_eq!(check(bound, Ok(b)), Err(Reason::Changed))
    }
    tx.emit(Event::Cancel);
    assert!(!f.commit(id));
    while rx.try_recv().is_ok() {}
    tx.emit(Event::Polish);
    let next = tx.active().unwrap();
    f.cancel(id);
    f.request_stop(id, Ok(b), Instant::now());
    assert!(f.stop(next).is_none());
    assert!(f.valid(next));
    tx.emit_with(Event::Toggle, || Err(Reason::Secure));
    assert_eq!(check(f.stop(next).unwrap().0, Ok(a)), Err(Reason::Secure));
    assert!(f.commit(next));
    assert!(!f.commit(next))
}

#[derive(Default)]
pub struct Clipboard(Option<arboard::Clipboard>);
impl Clipboard {
    /// Only for user-initiated copies. Automatic delivery must fail closed.
    pub fn write_explicit(&mut self, text: &str) -> Result<()> {
        #[cfg(target_os = "linux")]
        if crate::linux::wayland() && crate::linux::copy_explicit(text) {
            return Ok(());
        }
        self.write_arboard(text)
    }

    pub fn write(&mut self, text: &str) -> Result<()> {
        #[cfg(target_os = "linux")]
        if crate::linux::wayland() && crate::linux::write_wayland(text)? {
            return Ok(());
        }
        self.write_arboard(text)
    }

    fn write_arboard(&mut self, text: &str) -> Result<()> {
        if self.0.is_none() {
            self.0 = Some(arboard::Clipboard::new()?)
        }
        self.0.as_mut().unwrap().set_text(text)?;
        Ok(())
    }
}
/// A channel must be able to snapshot *all* formats and identify the reader.
/// Never approximate a change count by comparing text.
pub struct Receipt<S> {
    pub formats: S,
    pub change: u64,
    pub owner: u64,
}
pub trait PasteChannel {
    type Snapshot;
    fn target(&self) -> Bound;
    fn replace_preserving_formats(&mut self, text: &str)
    -> Result<Receipt<Self::Snapshot>, Reason>;
    fn paste(&mut self, target: Target) -> Result<(), Reason>;
    fn read_by(&self, change: u64, target: Target) -> bool;
    fn current(&self) -> Option<(u64, u64)>;
    /// Repeat the ownership check under the native clipboard lock.
    fn restore_if_current(&mut self, receipt: Receipt<Self::Snapshot>);
}
pub fn paste<C: PasteChannel>(channel: &mut C, bound: Bound, text: &str) -> Bound {
    static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = SERIAL.lock().map_err(|_| Reason::Unknown)?;
    let target = check(bound, channel.target())?;
    let receipt = channel.replace_preserving_formats(text)?;
    if let Err(reason) = check(bound, channel.target()).and_then(|t| channel.paste(t)) {
        // Partial means delivery may already be in flight. All other errors
        // here must be definitive pre-send rejections.
        if reason != Reason::Partial && channel.current() == Some((receipt.change, receipt.owner)) {
            channel.restore_if_current(receipt);
        }
        return Err(reason);
    }
    std::thread::sleep(Duration::from_millis(300));
    if !channel.read_by(receipt.change, target) {
        return Err(Reason::Partial);
    }
    if channel.current() == Some((receipt.change, receipt.owner)) {
        channel.restore_if_current(receipt);
    }
    Ok(target)
}
#[test]
fn user_copy_wins() {
    struct Fake {
        changed: bool,
        fail: Option<Reason>,
        read: bool,
        text: String,
    }
    impl PasteChannel for Fake {
        type Snapshot = String;
        fn target(&self) -> Bound {
            Ok(Target {
                pid: 1,
                window: 2,
                focus: 3,
            })
        }
        fn replace_preserving_formats(&mut self, text: &str) -> Result<Receipt<String>, Reason> {
            Ok(Receipt {
                formats: std::mem::replace(&mut self.text, text.into()),
                change: 5,
                owner: 1,
            })
        }
        fn paste(&mut self, _: Target) -> Result<(), Reason> {
            if let Some(reason) = self.fail {
                return Err(reason);
            }
            if self.changed {
                self.text = "user".into()
            }
            Ok(())
        }
        fn read_by(&self, _: u64, _: Target) -> bool {
            self.read
        }
        fn current(&self) -> Option<(u64, u64)> {
            Some(if self.changed { (6, 2) } else { (5, 1) })
        }
        fn restore_if_current(&mut self, receipt: Receipt<String>) {
            self.text = receipt.formats
        }
    }
    for (reason, want) in [(Reason::Changed, "old"), (Reason::Partial, "dictation")] {
        let mut f = Fake {
            fail: Some(reason),
            changed: false,
            read: false,
            text: "old".into(),
        };
        let t = f.target();
        assert_eq!(paste(&mut f, t, "dictation"), Err(reason));
        assert_eq!(f.text, want)
    }
    for (changed, read, want) in [
        (true, true, "user"),
        (false, true, "old"),
        (false, false, "dictation"),
    ] {
        let mut f = Fake {
            changed,
            fail: None,
            read,
            text: "old".into(),
        };
        let t = f.target();
        assert_eq!(paste(&mut f, t, "dictation").is_ok(), read);
        assert_eq!(f.text, want)
    }
}

#[cfg(any(windows, test))]
pub(crate) fn check_send_input(
    sent: u32,
    requested: usize,
    dispatched: &mut bool,
) -> Result<(), Reason> {
    *dispatched |= sent != 0;
    if sent == 0 {
        // Focus can change after preflight. A zero return cannot rule out
        // UIPI, so this segment must stay out of the automatic clipboard.
        return Err(Reason::Unknown);
    }
    if sent as usize != requested {
        return Err(Reason::Partial);
    }
    Ok(())
}

#[test]
fn zero_send_input_keeps_the_segment_private_without_claiming_a_prefix() {
    use lingnan_core::insertion::{Attempt, Transcript};

    let target = Target {
        pid: 1,
        window: 2,
        focus: 3,
    };
    let mut transcript = Transcript::default();
    transcript.record("A", Ok(target));
    let mut dispatched = false;
    let result = check_send_input(0, 2, &mut dispatched).map(|()| target);
    assert_eq!(result, Err(Reason::Unknown));
    assert!(!dispatched);
    let card = transcript
        .record_attempt("秘密", Attempt { result, dispatched })
        .unwrap();
    assert!(!card.possible_prefix);
    assert_eq!(card.text, "秘密");
    transcript.record("B", Ok(target));
    assert_eq!(transcript.clipboard(true, false), Some("AB"));

    assert_eq!(
        check_send_input(1, 2, &mut dispatched),
        Err(Reason::Partial)
    );
    assert!(dispatched);
    assert_eq!(check_send_input(2, 2, &mut dispatched), Ok(()));
    assert!(dispatched);
}

// RichEdit's IME may finish processing punctuation after the following
// letter. End a batch at that boundary and cap long runs by Unicode scalar,
// so the caller can require a UIA prefix match before queuing more input.
#[cfg(any(windows, test))]
pub(crate) fn rich_edit_batches(text: &str) -> impl Iterator<Item = &str> {
    let mut remaining = text;
    std::iter::from_fn(move || {
        if remaining.is_empty() {
            return None;
        }
        let mut end = 0;
        for ch in remaining.chars().take(8) {
            end += ch.len_utf8();
            if ch.is_ascii_punctuation() {
                break;
            }
        }
        let (batch, rest) = remaining.split_at(end);
        remaining = rest;
        Some(batch)
    })
}

#[test]
fn rich_edit_paces_punctuation_without_splitting_unicode_or_losing_dispatch() {
    let text = "Qwen3-ASR 和 Silero VAD。😀".repeat(4);
    let parts = rich_edit_batches(&text).collect::<Vec<_>>();
    assert_eq!(parts[0], "Qwen3-");
    assert!(parts[1].starts_with("ASR"));
    assert!(parts.iter().all(|s| (1..=8).contains(&s.chars().count())));
    assert_eq!(parts.concat(), text);
    assert_eq!(rich_edit_batches("").next(), None);
    let mut dispatched = false;
    check_send_input(12, 12, &mut dispatched).unwrap();
    assert_eq!(
        check_send_input(0, 6, &mut dispatched),
        Err(Reason::Unknown)
    );
    assert!(dispatched);
}

/// GUITHREADINFO allows GUI_CARETBLINKING, but no unknown or modal flags.
pub fn safe_gui_flags(flags: u32) -> bool {
    flags & !1 == 0
}
pub fn expected_edit(
    mut before: Vec<u16>,
    start: usize,
    end: usize,
    limit: usize,
    text: &str,
) -> Option<Vec<u16>> {
    if start > end || end > before.len() || text.contains('\0') {
        return None;
    }
    let replacement = text.encode_utf16().collect::<Vec<_>>();
    if before.len() - (end - start) + replacement.len() > limit {
        return None;
    }
    before.splice(start..end, replacement);
    Some(before)
}
#[test]
fn native_edit_guards() {
    assert!(safe_gui_flags(0) && safe_gui_flags(1));
    assert!(!safe_gui_flags(2) && !safe_gui_flags(0x81));
    assert_eq!(
        expected_edit(vec![65, 66], 1, 2, 3, "😀").unwrap(),
        "A😀".encode_utf16().collect::<Vec<_>>()
    );
    assert!(expected_edit(vec![65, 66], 1, 2, 2, "😀").is_none());
}

#[test]
fn last_control_cancels_active_session() {
    let (tx, rx, f) = channel();
    let tray = tx.clone();
    tx.emit(Event::Toggle);
    drop(tx);
    assert!(f.valid(1));
    drop(tray);
    assert!(rx.is_closed());
    assert!(!f.valid(1))
}

#[tokio::test]
async fn interrupt_inflight_without_polling_queue() {
    let (tx, _rx, fence) = channel();
    tx.emit(Event::Toggle);
    let f = fence.clone();
    let task = tokio::spawn(async move { f.invalidated(1).await });
    tokio::task::yield_now().await;
    tx.emit(Event::Cancel);
    tokio::time::timeout(Duration::from_secs(1), task)
        .await
        .unwrap()
        .unwrap();
    fence.invalidated(1).await;
}

#[test]
fn hotkey_without_delivery_and_loss_of_tray() {
    let (tx, _rx, f) = channel();
    let _key = tx.attach(Surface::Hotkey);
    let _esc = tx.attach(Surface::Escape);
    assert!(f.capabilities().stop && f.capabilities().cancel && !f.capabilities().ready());
    let tray = tx.attach(Surface::Tray);
    assert!(f.capabilities().ready() && !f.capabilities().review);
    tx.emit(Event::Toggle);
    drop(tray);
    assert!(!f.valid(1) && f.fault(1).is_some() && !f.commit(1));
    let _terminal = tx.attach(Surface::Terminal);
    assert!(f.capabilities().review);
    tx.emit(Event::Toggle);
    drop(tx.attach(Surface::Tray));
    assert!(f.valid(2))
}

#[test]
fn recovery_cutoff_boundaries_and_stale_confirmation() {
    for (ms, allowed) in [
        (99, true),
        (100, false),
        (101, false),
        (1799, false),
        (1800, false),
        (1801, false),
    ] {
        let (tx, _rx, f) = channel();
        tx.emit(Event::Toggle);
        // Stop can arrive while retiring the old device, before we know its end.
        f.capture_stop(1, || Err(Reason::Unknown));
        let (_, cutoff) = f.stop(1).unwrap();
        let end = cutoff - Duration::from_millis(ms);
        f.begin_recovery(1, end);
        f.watch_recovery(1);
        assert_eq!(f.valid(1), allowed);
        assert_eq!(f.finish_recovery(1, None).is_ok(), allowed);
        assert_eq!(f.fault(1).is_none(), allowed);
        assert_eq!(f.commit(1), allowed);
        tx.emit(Event::Toggle);
        f.begin_recovery(2, end);
        assert!(f.finish_recovery(1, Some(end)).is_err());
        assert!(
            f.finish_recovery(2, Some(end + Duration::from_millis(99)))
                .is_ok()
        );
        assert!(f.valid(2));
    }
}

#[test]
fn recovery_watchdog_uses_old_clock_while_open_blocks() {
    for ms in [1799, 1800, 1801] {
        let (events, _rx, f) = channel();
        events.emit(Event::Toggle);
        let end = Instant::now();
        f.begin_recovery(1, end);
        f.watch_recovery_at(1, end + Duration::from_millis(ms));
        assert_eq!(f.valid(1), ms < 1800);
        assert_eq!(f.fault(1).is_some(), ms >= 1800);
    }
}
