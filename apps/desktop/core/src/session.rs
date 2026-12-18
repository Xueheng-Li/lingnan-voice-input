//! Monotonic milliseconds since session start. Each session owns its requests.
use crate::{asr::Failure, config::Mode};
use std::collections::{BTreeMap, VecDeque};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Starting,
    Listening,
    Recovering,
    Draining,
    Cancelled,
    Finished,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Notice {
    Stall,
    Failover,
    LocalStall,
    BackupStall,
    Silent,
}
impl Notice {
    pub fn display(self) -> (&'static str, u64) {
        match self {
            Self::BackupStall => ("备用线路转写停滞，正在检查重试队列", 6000),
            Self::LocalStall => ("转写连不上，未授权备用线路，正在检查重试队列", 6000),
            Self::Silent => ("没有检测到语音，请检查输入设备", 4000),
            Self::Stall => ("转写连不上，正在切换线路… 录音没丢，正在自动重试", 6000),
            Self::Failover => ("已临时切到公网转写 本地转写恢复后会自动切回", 4000),
        }
    }
}
#[derive(Default, Debug)]
pub struct Tick {
    pub notice: Option<Notice>,
    pub pump: bool,
    pub retry_fallback: bool,
    pub probe: bool,
    pub switched: bool,
}

pub struct Session {
    pub id: u64,
    pub phase: Phase,
    pub fallback: bool,
    pub failures: u32,
    authorized: bool,
    last_speech: Option<u64>,
    last_input: u64,
    success: u64,
    stall: bool,
    announced: bool,
    probing: bool,
    probe_at: u64,
    warned: bool,
    notice: Option<(Notice, u64)>,
}
impl Session {
    pub fn new(id: u64, authorized: bool) -> Self {
        Self {
            id,
            phase: Phase::Starting,
            fallback: false,
            failures: 0,
            authorized,
            last_speech: None,
            last_input: 0,
            success: 0,
            stall: false,
            announced: false,
            probing: false,
            probe_at: 0,
            warned: false,
            notice: None,
        }
    }
    /// Local VAD activity suppresses the silence prompt, but cannot signal
    /// an ASR stall until an actual segment has gone out.
    pub fn input(&mut self, now: u64) {
        if self.phase == Phase::Listening {
            if matches!(self.notice, Some((Notice::Silent, _))) {
                self.notice = None;
            }
            self.last_input = now;
        }
    }
    pub fn speech(&mut self, now: u64) {
        self.input(now);
        if self.phase == Phase::Listening {
            self.last_speech = Some(now)
        }
    }
    pub fn accepts(&self, id: u64) -> bool {
        self.id == id
            && matches!(
                self.phase,
                Phase::Listening | Phase::Recovering | Phase::Draining
            )
    }
    pub fn cancel(&mut self) {
        if self.phase != Phase::Finished {
            self.phase = Phase::Cancelled
        }
    }
    pub fn outcome(&mut self, id: u64, now: u64, result: Result<(), Failure>) {
        if !self.accepts(id) {
            return;
        }
        match result {
            Ok(()) => {
                self.success = now;
                self.failures = 0;
                self.stall = false;
                if matches!(
                    self.notice,
                    Some((Notice::Stall | Notice::LocalStall | Notice::BackupStall, _))
                ) {
                    self.notice = None
                }
            }
            Err(e) if e.retryable() => self.failures = self.failures.saturating_add(1),
            _ => (),
        }
    }
    pub fn response(&mut self, id: u64, now: u64, result: &Result<String, Failure>, stale: bool) {
        if !self.accepts(id) || stale {
            return;
        }
        match result {
            Ok(raw) if raw.trim().is_empty() || crate::filter::hallucination(raw) => {
                self.failures = 0
            }
            Ok(_) => self.outcome(id, now, Ok(())), // includes a genuine filler-only answer
            Err(e) => self.outcome(id, now, Err(e.clone())),
        }
    }
    pub fn visible(&self, now: u64) -> Option<Notice> {
        self.notice
            .filter(|(_, until)| now < *until)
            .map(|(n, _)| n)
    }
    pub fn tick(&mut self, now: u64) -> Tick {
        let mut t = Tick::default();
        if self.phase != Phase::Listening {
            return t;
        }
        let stall = !self.stall
            && now.saturating_sub(self.success) > 10000
            && self
                .last_speech
                .is_some_and(|s| now.saturating_sub(s) <= 10000);
        if stall {
            self.stall = true;
            t.notice = Some(if self.fallback {
                Notice::BackupStall
            } else if self.authorized {
                Notice::Stall
            } else {
                Notice::LocalStall
            })
        }
        // Stall changes the retry destination immediately. Ordinary three-strike
        // routing takes effect only after this tick's single retry slot.
        t.pump = true;
        t.retry_fallback = self.fallback || (stall && self.authorized);
        if !self.fallback && self.authorized && (stall || self.failures >= 3) {
            self.fallback = true;
            self.failures = 0;
            t.switched = true;
            self.probe_at = now;
            if !stall && !self.announced {
                self.announced = true;
                t.notice = Some(Notice::Failover)
            }
        }
        if self.fallback && !self.probing && now.saturating_sub(self.probe_at) >= 10000 {
            self.probing = true;
            self.probe_at = now;
            t.probe = true
        }
        if t.notice.is_none()
            && !self.warned
            && now.saturating_sub(self.last_input) > 8000
            && !self.stall
        {
            self.warned = true;
            t.notice = Some(Notice::Silent)
        }
        if let Some(n) = t.notice {
            self.notice = Some((n, now + n.display().1))
        }
        t
    }
    pub fn probed(&mut self, id: u64, healthy: bool) {
        if self.id != id || !self.probing {
            return;
        }
        self.probing = false;
        if self.phase == Phase::Listening && healthy {
            self.fallback = false;
            self.failures = 0
        }
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Key {
    pub session: u64,
    pub number: u64,
}
pub struct Ordered<T> {
    id: u64,
    next: u64,
    waiting: BTreeMap<u64, T>,
}
impl<T> Ordered<T> {
    pub fn new(id: u64) -> Self {
        Self {
            id,
            next: 0,
            waiting: BTreeMap::new(),
        }
    }
    pub fn submit(&mut self, key: Key, item: T) -> Vec<T> {
        if key.session != self.id || key.number < self.next {
            return vec![];
        }
        self.waiting.entry(key.number).or_insert(item);
        let mut ready = vec![];
        while let Some(v) = self.waiting.remove(&self.next) {
            ready.push(v);
            self.next += 1
        }
        ready
    }
}
pub struct Job<T> {
    pub key: Key,
    pub payload: T,
    pub attempts: u32,
    born: Option<u64>,
    due: u64,
}
impl<T> Job<T> {
    pub fn new(key: Key, payload: T) -> Self {
        Self {
            key,
            payload,
            attempts: 0,
            born: None,
            due: 0,
        }
    }
    pub fn stale(&self, id: u64, now: u64) -> bool {
        self.key.session != id || self.born.is_some_and(|n| now.saturating_sub(n) > 12000)
    }
    pub fn retry(mut self, now: u64, mode: Mode, queue: &mut VecDeque<Self>) -> bool {
        if self.attempts >= 3 || mode == Mode::Hybrid {
            return false;
        }
        self.born.get_or_insert(now);
        self.due = now + (800_u64 << self.attempts).min(6000);
        self.attempts += 1;
        queue.push_back(self);
        true
    }
    pub fn due(&self, now: u64) -> bool {
        now >= self.due
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn listening() -> Session {
        let mut s = Session::new(7, true);
        s.phase = Phase::Listening;
        s
    }
    #[test]
    fn stall_with_zero_errors_then_recover() {
        let mut s = listening();
        s.speech(11000);
        let t = s.tick(12000);
        assert!(t.pump && t.switched && s.fallback);
        assert_eq!(t.notice, Some(Notice::Stall));
        assert_eq!(s.tick(16000).notice, None);
        s.outcome(7, 17000, Ok(()));
        s.speech(27000);
        let t = s.tick(28000);
        assert!(!t.switched && t.probe);
        assert_eq!(t.notice, Some(Notice::BackupStall));
        assert!(!s.tick(40000).probe);
        s.probed(8, true);
        assert!(s.fallback);
        s.probed(7, false);
        assert!(s.fallback);
        assert!(s.tick(42000).probe);
        s.probed(7, true);
        assert!(!s.fallback)
    }
    #[test]
    fn silence_warning_once_after_eight_seconds() {
        let mut s = listening();
        assert_eq!(s.tick(8000).notice, None);
        s.speech(9000);
        assert_eq!(s.tick(20000).notice, Some(Notice::Silent));
        s.speech(21000);
        assert_eq!(s.tick(32000).notice, None);
    }
    #[test]
    fn stall_boundaries() {
        for (speech, success, phase, want) in [
            (1999, 0, Phase::Listening, false),
            (2000, 0, Phase::Listening, true),
            (11000, 2000, Phase::Listening, false),
            (11000, 8000, Phase::Listening, false),
            (11000, 0, Phase::Recovering, false),
            (11000, 0, Phase::Draining, false),
        ] {
            let mut s = listening();
            s.outcome(7, success, Ok(()));
            s.speech(speech);
            s.phase = phase;
            assert_eq!(s.tick(12000).switched, want)
        }
    }
    #[test]
    fn three_strikes_and_permission() {
        for authorized in [true, false] {
            let mut s = listening();
            s.authorized = authorized;
            for (err, n) in [
                (Failure::Network, 1),
                (Failure::Status(401), 1),
                (Failure::Status(503), 2),
                (Failure::Status(500), 3),
            ] {
                s.outcome(7, 0, Err(err));
                assert_eq!(s.failures, n)
            }
            let t = s.tick(4000);
            assert_eq!(s.fallback, authorized);
            assert_eq!(t.notice, authorized.then_some(Notice::Failover));
            s.outcome(7, 5000, Ok(()));
            assert_eq!(s.failures, 0);
            if authorized {
                assert!(s.tick(16000).probe);
                s.probed(7, true)
            }
            for _ in 0..3 {
                s.outcome(7, 17000, Err(Failure::Network))
            }
            assert_ne!(s.tick(20000).notice, Some(Notice::Failover));
            s.cancel();
            assert!(!s.accepts(7))
        }
    }
    #[test]
    fn link_health_and_routing() {
        for (raw, stale, stall) in [
            (" ", false, true),
            ("ai ai ai ai ai ai ai ai ai ai", false, true),
            ("文本", true, true),
            ("嗯", false, false),
            ("文本", false, false),
        ] {
            let mut s = listening();
            s.speech(11000);
            s.response(7, 11500, &Ok(raw.into()), stale);
            let tick = s.tick(12000);
            assert_eq!(tick.retry_fallback, stall);
            if stall {
                assert_eq!(s.visible(17999), Some(Notice::Stall));
                assert_eq!(s.visible(18000), None)
            }
        }
        let mut s = listening();
        s.authorized = false;
        s.speech(11000);
        assert_eq!(s.tick(12000).notice, Some(Notice::LocalStall));
        assert!(!s.fallback);
        s.response(7, 13000, &Ok("有效".into()), false);
        assert_eq!(s.visible(13000), None);
        let mut s = listening();
        s.failures = 3;
        let t = s.tick(4000);
        assert!(t.switched && !t.retry_fallback)
    }
    #[test]
    fn ordering_and_stale_retry() {
        let mut order = Ordered::new(2);
        let k = Key {
            session: 2,
            number: 1,
        };
        assert!(order.submit(k, 1).is_empty());
        assert!(order.submit(k, 2).is_empty());
        assert!(
            order
                .submit(
                    Key {
                        session: 1,
                        number: 0
                    },
                    99
                )
                .is_empty()
        );
        assert_eq!(
            order.submit(
                Key {
                    session: 2,
                    number: 0
                },
                0
            ),
            [0, 1]
        );
        assert!(order.submit(k, 2).is_empty());
        let mut q = VecDeque::new();
        assert!(Job::new(k, ()).retry(0, Mode::Standard, &mut q));
        assert!(!q[0].due(799) && q[0].due(800));
        assert!(q[0].stale(2, 12001));
        assert!(q[0].stale(3, 0))
    }
}
