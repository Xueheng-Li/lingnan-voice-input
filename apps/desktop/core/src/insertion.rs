//! The caller binds a target at speech completion, then checks again at insertion.
use std::collections::VecDeque;
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Target {
    pub pid: u32,
    pub window: usize,
    pub focus: usize,
}
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Reason {
    Secure,
    Unknown,
    Changed,
    Elevated,
    Unsupported,
    Partial,
}
impl Reason {
    pub fn message(self) -> &'static str {
        match self {
            Self::Secure => "安全输入，仅可手动复制",
            Self::Unknown => "无法确认焦点或安全输入，仅可手动复制",
            Self::Changed => "目标已改变",
            Self::Elevated => "目标权限较高",
            Self::Unsupported => "请手动粘贴",
            Self::Partial => "可能已输入部分文字，请核对后手动补齐",
        }
    }
}
pub type Bound = Result<Target, Reason>;
pub fn check(bound: Bound, current: Bound) -> Bound {
    let a = bound?;
    let b = current?;
    if a != b { Err(Reason::Changed) } else { Ok(a) }
}
pub fn secure(pid: u32, active: bool, holder: Option<u32>) -> bool {
    active && holder.is_none_or(|p| p == pid)
}
#[derive(Clone)]
pub struct Card {
    pub text: String,
    pub reason: Reason,
}
#[derive(Default)]
pub struct Cards {
    recent: VecDeque<Card>,
    pub batch: Vec<Card>,
    remaining: u64,
    running: Option<u64>,
    hover: bool,
}
impl Cards {
    pub fn add(&mut self, c: Card, now: u64) {
        self.recent.push_back(c.clone());
        if self.recent.len() > 20 {
            self.recent.pop_front();
        }
        self.batch.push(c);
        self.restart(now)
    }
    fn restart(&mut self, now: u64) {
        self.remaining = 20000;
        self.running = (!self.hover).then_some(now)
    }
    pub fn reopen(&mut self, now: u64) {
        self.batch = self.recent.iter().cloned().collect();
        self.restart(now)
    }
    pub fn combined(&self) -> String {
        self.batch.iter().map(|c| c.text.as_str()).collect()
    }
    pub fn copied(&mut self, now: u64) {
        self.remaining = 1600;
        self.running = Some(now)
    }
    pub fn tick(&mut self, now: u64, hover: bool) {
        if let Some(start) = self.running {
            self.remaining = self.remaining.saturating_sub(now.saturating_sub(start))
        }
        self.hover = hover;
        self.running = (!hover).then_some(now);
        if self.remaining == 0 {
            self.batch.clear()
        }
    }
}

#[derive(Default)]
pub struct Transcript {
    pub inserted: usize,
    pub withheld: usize,
    full: String,
    pub last: Option<Target>,
}
impl Transcript {
    pub fn record(&mut self, text: &str, result: Bound) -> Option<Card> {
        use unicode_segmentation::UnicodeSegmentation;
        if text.is_empty() {
            return None;
        }
        if !matches!(result, Err(Reason::Secure | Reason::Unknown)) {
            self.full.push_str(text)
        }
        match result {
            Ok(target) => {
                self.inserted += text.graphemes(true).count();
                self.last = Some(target);
                None
            }
            Err(reason) => {
                self.withheld += 1;
                self.last = None;
                Some(Card {
                    text: text.into(),
                    reason,
                })
            }
        }
    }
    pub fn clipboard(&self, enabled: bool, cancelled: bool) -> Option<&str> {
        let s = self.full.trim();
        (enabled && !cancelled && !s.is_empty()).then_some(s)
    }
}
#[test]
fn secure_and_copy() {
    let target = Target {
        pid: 42,
        window: 1,
        focus: 2,
    };
    assert!(secure(42, true, None) && secure(42, true, Some(42)) && !secure(42, true, Some(5)));
    assert_eq!(
        check(Ok(target), Ok(Target { focus: 3, ..target })),
        Err(Reason::Changed)
    );
    let mut t = Transcript::default();
    t.record(" A", Ok(target));
    t.record("秘密", Err(Reason::Secure));
    t.record("B ", Err(Reason::Changed));
    assert_eq!(t.clipboard(true, false), Some("AB"));
    assert_eq!(t.clipboard(true, true), None);
    assert_eq!(t.clipboard(false, false), None);
}
#[test]
fn card_timers() {
    let mut c = Cards::default();
    for _ in 0..21 {
        c.add(
            Card {
                text: "甲".into(),
                reason: Reason::Changed,
            },
            0,
        )
    }
    c.tick(1000, true);
    c.tick(22000, false);
    assert_eq!(c.batch.len(), 21);
    c.copied(22000);
    c.tick(23600, false);
    assert!(c.batch.is_empty());
    c.reopen(24000);
    assert_eq!(c.combined(), "甲".repeat(20))
}
