//! The message pump can outlive Explorer. Only a registered icon counts as
//! a delivery surface; a pump by itself never grants recording permission.
use crate::desktop::{Events, Lease, Surface};
use std::time::{Duration, Instant};

const MIN: Duration = Duration::from_millis(200);
const MAX: Duration = Duration::from_secs(3);
pub(crate) struct Registration {
    icon: Option<Lease>,
    _pump: Lease,
    next: Instant,
    delay: Duration,
}
impl Registration {
    pub fn new(tx: &Events, now: Instant) -> Self {
        Self {
            icon: None,
            _pump: tx.attach(Surface::TrayPump),
            next: now,
            delay: MIN,
        }
    }
    pub fn restart(&mut self, now: Instant) {
        self.icon.take();
        self.next = now;
        self.delay = MIN;
    }
    pub fn update(
        &mut self,
        tx: &Events,
        now: Instant,
        changed: bool,
        notify: impl FnOnce(bool) -> bool,
    ) {
        let online = self.icon.is_some();
        if now < self.next && !(online && changed) {
            return;
        }
        if notify(online) {
            self.icon.get_or_insert_with(|| tx.attach(Surface::Tray));
            self.delay = MIN;
            // Detect a missing shell even when the face hasn't changed.
            self.next = now + MAX;
        } else {
            self.icon.take();
            self.next = now + self.delay;
            self.delay = (self.delay * 2).min(MAX);
        }
    }
}

#[test]
fn explorer_loss_stops_session_but_keeps_recovery_and_hotkey_conflicts_safe() {
    use crate::desktop::{Event, channel};
    for hotkey in [true, false] {
        for phase in ["idle", "recording", "draining", "menu"] {
            let (tx, mut rx, fence) = channel();
            let _key = hotkey.then(|| tx.attach(Surface::Hotkey));
            let mut now = Instant::now();
            let mut shell = Registration::new(&tx, now);
            shell.update(&tx, now, false, |online| {
                assert!(!online);
                false
            });
            assert!(fence.capabilities().recovering);
            tx.emit(Event::Toggle);
            assert!(tx.active().is_none());
            shell.update(&tx, now, true, |_| panic!("backoff bypassed"));
            now += MIN;
            shell.update(&tx, now, false, |online| !online);
            assert!(fence.capabilities().ready());
            if phase != "idle" {
                tx.emit(Event::Toggle);
                if phase == "draining" {
                    fence.capture_stop(1, || Err(lingnan_core::insertion::Reason::Unknown));
                }
                assert!(fence.valid(1));
            }
            if phase == "menu" {
                shell.restart(now);
            } else {
                if phase == "idle" {
                    now += MAX;
                }
                shell.update(&tx, now, phase != "idle", |online| {
                    assert!(online);
                    false
                });
            }
            if phase != "idle" {
                assert!(fence.fault(1).is_some());
                assert!(!fence.commit(1));
            }
            for _ in 0..6 {
                now += MAX;
                shell.update(&tx, now, false, |online| {
                    assert!(!online);
                    false
                });
                tx.emit(Event::Toggle);
                assert!(fence.capabilities().recovering && tx.active().is_none());
            }
            shell.restart(now);
            shell.update(&tx, now, false, |online| !online);
            tx.emit(Event::Toggle);
            assert!(tx.active().is_some());
            while rx.try_recv().is_ok() {}
            drop(shell);
            assert!(!fence.capabilities().recovering && !fence.capabilities().ready());
            assert!(matches!(rx.try_recv(), Ok(Event::Wake)));
        }
    }
}

#[test]
fn terminal_keeps_session_live_during_shell_recovery_without_hotkey() {
    use crate::desktop::{Event, channel};
    let (tx, _rx, fence) = channel();
    let terminal = tx.attach(Surface::Terminal);
    let now = Instant::now();
    let mut shell = Registration::new(&tx, now);
    shell.update(&tx, now, false, |online| !online);
    tx.emit(Event::Toggle);
    shell.restart(now);
    shell.update(&tx, now, false, |_| false);
    assert!(fence.valid(1) && fence.capabilities().ready());
    shell.update(&tx, now + MIN, false, |online| !online);
    drop(terminal);
    assert!(fence.valid(1) && fence.capabilities().ready());
}
