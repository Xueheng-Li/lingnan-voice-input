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
}
impl Keys {
    pub fn tick(&mut self, tx: &Events, now: u64) {
        if self.taps > 0 && now >= self.last + 350 {
            if self.taps == 2 && tx.active().is_none() {
                tx.emit(Event::Toggle)
            }
            self.taps = 0;
        }
        if self.locked != tx.active() {
            self.locked = None
        }
    }
    pub fn key(&mut self, tx: &Events, k: KeyEvent, now: u64) -> bool {
        self.tick(tx, now);
        let press = k.kind == KeyEventKind::Press;
        let release = k.kind == KeyEventKind::Release;
        if k.code == KeyCode::Esc && press {
            *self = Self::default();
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
                if press && k.modifiers.is_empty() && now >= self.cooldown {
                    if let Some(id) = self.locked {
                        self.hold = Some((id, now, true))
                    } else if tx.active().is_none() {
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
