//! Terminal function keys are opt-in equivalents only on real release-capable
//! paths. No synthetic release for Portal, RegisterHotKey, or legacy terminals.
use crossterm::event::{KeyCode, KeyEvent, KeyEventKind};
use lingnan_platform::desktop::{Event, Events};

#[derive(Default)]
pub struct Keys {
    down: Option<Option<u64>>,
    taps: usize,
    last: u64,
    hold: Option<(u64, u64, bool)>,
    locked: Option<u64>,
    cooldown: u64,
    awaiting: Option<bool>,
}
impl Keys {
    pub fn tick(&mut self, tx: &Events, now: u64) {
        if self.taps > 0 && now >= self.last + 350 {
            if self.taps == 2 && tx.active().is_none() {
                tx.emit(Event::Toggle)
            }
            self.taps = 0;
        }
        if let Some((id, _, _)) = self.hold
            && !tx.valid(id)
        {
            self.hold = None;
            self.locked = None;
            self.awaiting = Some(true);
        }
        if self.locked.is_some_and(|id| !tx.valid(id)) {
            self.locked = None;
            self.cooldown = now + 400
        }
    }
    pub fn key(&mut self, tx: &Events, k: KeyEvent, now: u64) -> bool {
        self.tick(tx, now);
        let press = k.kind == KeyEventKind::Press;
        let release = k.kind == KeyEventKind::Release;
        if k.code == KeyCode::Esc && press {
            self.down = None;
            self.taps = 0;
            if self.hold.take().is_some() || self.awaiting == Some(false) && self.locked.is_some() {
                self.awaiting = Some(true);
            } else if self.locked.is_some() {
                self.cooldown = now + 400
            }
            self.locked = None;
            return false;
        }
        if press && (k.code != KeyCode::F(8) || !k.modifiers.is_empty()) {
            self.down = None;
            self.taps = 0;
        }
        if press
            && k.code != KeyCode::F(9)
            && let Some((id, start, locked)) = self.hold
            && (locked || now < start + 350)
        {
            if !locked {
                tx.chord(id)
            }
            self.hold = None;
            self.awaiting = Some(!locked);
            return true;
        }
        match k.code {
            KeyCode::F(8) => {
                if press && k.modifiers.is_empty() {
                    self.down = Some(tx.active())
                }
                if release
                    && let Some(epoch) = self.down.take()
                    && epoch == tx.active()
                    && k.modifiers.is_empty()
                {
                    if let Some(id) = epoch {
                        tx.release(id)
                    } else {
                        self.last = now;
                        self.taps += 1;
                        if self.taps == 3 {
                            self.taps = 0;
                            tx.emit(Event::Polish)
                        }
                    }
                }
            }
            KeyCode::F(9) => {
                if let Some(arms) = self.awaiting {
                    if release {
                        if arms {
                            self.cooldown = now + 400
                        }
                        self.awaiting = None
                    }
                    return true;
                }
                if press && self.hold.is_none() {
                    if !k.modifiers.is_empty() || now < self.cooldown {
                        self.awaiting = Some(false)
                    } else if let Some(id) = tx.active() {
                        self.hold = Some((id, now, true))
                    } else {
                        tx.emit(Event::Toggle);
                        self.hold = tx.active().map(|id| (id, now, false));
                    }
                }
                if release
                    && let Some((id, start, locked)) = self.hold.take()
                    && tx.active() == Some(id)
                {
                    if locked || now >= start + 350 {
                        tx.release(id);
                        self.locked = None;
                        self.cooldown = now + 400
                    } else {
                        self.locked = Some(id);
                        tx.lock(id)
                    }
                }
            }
            _ => return false,
        }
        true
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crossterm::event::KeyModifiers;
    fn key(n: u8, kind: KeyEventKind) -> KeyEvent {
        KeyEvent::new_with_kind(KeyCode::F(n), KeyModifiers::NONE, kind)
    }
    #[test]
    fn cancel_waits_for_release_then_cools_down() {
        use KeyEventKind::*;
        for esc in [true, false] {
            let (tx, _rx, f) = lingnan_platform::desktop::channel();
            let mut g = Keys::default();
            g.key(&tx, key(9, Press), 0);
            if esc {
                assert!(!g.key(&tx, KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE), 50));
                tx.emit(Event::Cancel);
            } else {
                g.key(&tx, key(2, Press), 50);
            }
            assert!(!f.commit(1));
            g.key(&tx, key(9, Press), 70);
            g.key(&tx, key(9, Release), 80);
            for n in [100, 479] {
                g.key(&tx, key(9, Press), n);
                assert_eq!(tx.active(), None);
                g.key(&tx, key(9, Release), n);
            }
            g.key(&tx, key(9, Press), 480);
            assert_eq!(tx.active(), Some(2))
        }
    }
    #[test]
    fn f9_stops_external_session_only_on_clean_release() {
        use KeyEventKind::*;
        let (tx, _rx, f) = lingnan_platform::desktop::channel();
        tx.emit(Event::Toggle);
        let mut g = Keys::default();
        g.key(&tx, key(9, Press), 0);
        g.key(&tx, key(2, Press), 5);
        g.key(&tx, key(9, Release), 8);
        assert!(f.stop(1).is_none());
        g.key(&tx, key(9, Press), 20);
        g.key(&tx, key(9, Release), 30);
        assert!(f.stop(1).is_some());
    }
    #[test]
    fn triple_and_chord_and_old_release() {
        use KeyEventKind::*;
        let (tx, mut rx, f) = lingnan_platform::desktop::channel();
        let mut g = Keys::default();
        for t in [0, 100, 200] {
            g.key(&tx, key(8, Press), t);
            g.key(&tx, key(8, Release), t + 50);
        }
        assert!(matches!(rx.try_recv(), Ok(Event::Start(1, true))));
        assert!(f.commit(1));
        g.key(&tx, key(9, Press), 500);
        g.key(&tx, key(2, Press), 550);
        assert!(f.silent(2) && !f.commit(2));
        g.key(&tx, key(9, Release), 580);
        g.key(&tx, key(9, Press), 1100);
        g.key(&tx, key(9, Release), 1150);
        assert!(f.locked(3));
        g.key(&tx, key(9, Press), 1500);
        f.commit(3);
        tx.emit(Event::Toggle);
        g.key(&tx, key(9, Release), 1600);
        assert!(f.stop(4).is_none());
    }
}
