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
    Unverified,
    Incomplete,
    Late,
}
impl Reason {
    pub fn message(self) -> &'static str {
        match self {
            Self::Secure => "安全输入，仅可手动复制",
            Self::Unknown => "无法确认焦点或安全输入，仅可手动复制",
            Self::Changed => "目标已改变",
            Self::Elevated => "目标权限较高",
            Self::Unsupported => "请手动粘贴",
            Self::Late => "已超过自动粘贴时限，请手动复制",
            Self::Incomplete => "转写不完整，仅供手动核对",
            Self::Unverified => "目标已读取文字，尚未确认插入，请先核对",
            Self::Partial => "可能已输入部分文字，请核对后手动补齐",
        }
    }
}
pub type Bound = Result<Target, Reason>;
pub fn check(bound: Bound, current: Bound) -> Bound {
    for private in [Reason::Secure, Reason::Unknown, Reason::Elevated] {
        if bound == Err(private) || current == Err(private) {
            return Err(private);
        }
    }
    let a = bound?;
    let b = current?;
    if a != b { Err(Reason::Changed) } else { Ok(a) }
}
pub fn secure(pid: u32, active: bool, holder: Option<u32>) -> bool {
    active && holder.is_none_or(|p| p == pid)
}
/// Foreground/privacy evidence is independent of possible delivery.
pub struct Attempt {
    pub result: Bound,
    pub dispatched: bool,
}
impl Attempt {
    pub fn unconfirmed(&self) -> bool {
        (self.dispatched && self.result.is_err())
            || matches!(self.result, Err(Reason::Partial | Reason::Unverified))
    }
}
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub enum CardScope {
    #[default]
    Standalone,
    Segment(u64),
    Session(u64),
}

#[derive(Clone)]
pub struct Card {
    pub scope: CardScope,
    pub possible_prefix: bool,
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
impl Card {
    pub fn message(&self) -> &'static str {
        if self.possible_prefix {
            Reason::Partial.message()
        } else {
            self.reason.message()
        }
    }
}
impl Cards {
    pub fn recent_count(&self) -> usize {
        self.recent.len()
    }
    pub fn remember(&mut self, c: Card) {
        // A full recovery replaces only cards from this dictation. Apply
        // the same rule to the visible batch and to reopened history.
        if let CardScope::Session(id) = c.scope {
            let keep = |prior: &Card| !matches!(prior.scope, CardScope::Segment(n) | CardScope::Session(n) if n == id);
            self.batch.retain(keep);
            self.recent.retain(keep);
        }
        self.recent.push_back(c);
        if self.recent.len() > 20 {
            self.recent.pop_front();
        }
    }
    pub fn add(&mut self, c: Card, now: u64) {
        self.remember(c.clone());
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
    pub fn copy_card(&mut self, index: usize, now: u64, write: impl FnOnce(&str) -> bool) -> bool {
        let Some(card) = self.batch.get(index) else {
            return false;
        };
        if !write(&card.text) {
            return false;
        }
        self.copied(now);
        true
    }
    pub fn copied(&mut self, now: u64) {
        self.remaining = 1600;
        self.running = Some(now)
    }
    pub fn remaining_ms(&self) -> u64 {
        self.remaining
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
    pub late: bool,
    full: String,
    uncertain: bool,
    pub private_target: bool,
    pub last: Option<Target>,
}
impl Transcript {
    pub fn uncertain(&self) -> bool {
        self.uncertain
    }
    // Observe the binding independently of ASR success or cleaned text.
    pub fn observe(&mut self, bound: Bound) {
        self.private_target |= matches!(
            bound,
            Err(Reason::Secure | Reason::Elevated | Reason::Unknown)
        );
    }
    pub fn record_draft(&mut self, text: &str, late: bool, incomplete: bool) -> Option<Card> {
        // A late draft must trigger session recovery and retain the warning.
        self.late |= late;
        self.record(
            text,
            Err(if incomplete {
                Reason::Incomplete
            } else {
                Reason::Late
            }),
        )
    }
    pub fn record(&mut self, text: &str, result: Bound) -> Option<Card> {
        self.record_attempt(
            text,
            Attempt {
                result,
                dispatched: false,
            },
        )
    }
    pub fn record_attempt(&mut self, text: &str, attempt: Attempt) -> Option<Card> {
        let result = attempt.result;
        let possible_prefix = attempt.unconfirmed();
        self.uncertain |= possible_prefix;
        self.late |= result == Err(Reason::Late);
        self.observe(result);
        use unicode_segmentation::UnicodeSegmentation;
        if text.is_empty() {
            return None;
        }
        if !possible_prefix
            && !matches!(
                result,
                Err(Reason::Secure | Reason::Unknown | Reason::Elevated | Reason::Incomplete)
            )
        {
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
                    scope: CardScope::Standalone,
                    possible_prefix,
                    text: text.into(),
                    reason,
                })
            }
        }
    }
    pub fn clipboard(&self, enabled: bool, cancelled: bool) -> Option<&str> {
        let s = self.full.trim();
        (enabled && !cancelled && !self.late && !self.uncertain && !s.is_empty()).then_some(s)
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
    t.record("残稿", Err(Reason::Incomplete));
    t.record("秘密", Err(Reason::Secure));
    t.record("B ", Err(Reason::Changed));
    assert_eq!(t.clipboard(true, false), Some("AB"));
    assert_eq!(t.clipboard(true, true), None);
    assert_eq!(t.clipboard(false, false), None);
}
#[test]
fn visible_batch_preserves_order_beyond_recent_limit() {
    let mut c = Cards::default();
    for n in 1..=21 {
        c.tick(n * 2000, false);
        c.add(
            Card {
                scope: CardScope::Standalone,
                possible_prefix: false,
                text: format!("[{n}]"),
                reason: Reason::Unknown,
            },
            n * 2000,
        );
    }
    let expected = |start| (start..=21).map(|i| format!("[{i}]")).collect::<String>();
    assert_eq!(c.combined(), expected(1));
    c.tick(62000, false);
    assert!(c.batch.is_empty());
    c.reopen(63000);
    assert_eq!(c.combined(), expected(2));
}
#[test]
fn card_timers() {
    let mut c = Cards::default();
    for _ in 0..21 {
        c.add(
            Card {
                scope: CardScope::Standalone,
                possible_prefix: false,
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

#[test]
fn privacy_dominates_all_insertion_errors() {
    use Reason::*;
    let cases = [
        Ok(Target {
            pid: 1,
            window: 2,
            focus: 3,
        }),
        Err(Changed),
        Err(Elevated),
        Err(Unsupported),
        Err(Partial),
        Err(Unknown),
        Err(Secure),
    ];
    for a in cases {
        for b in cases {
            let mut transcript = Transcript::default();
            transcript.record("A", cases[0]);
            transcript.record("X", check(a, b));
            transcript.record("B", cases[0]);
            let private = [a, b]
                .iter()
                .any(|t| matches!(t, Err(Unknown | Secure | Elevated)));
            assert_eq!(
                transcript.clipboard(true, false),
                if check(a, b) == Err(Partial) {
                    None
                } else {
                    Some(if private { "AB" } else { "AXB" })
                },
                "{a:?} {b:?}"
            );
        }
    }
}

#[test]
fn uipi_blocked_password_query_requires_explicit_copy() {
    let mut transcript = Transcript::default();
    let mut cards = Cards::default();
    let blocked = check(Err(Reason::Unsupported), Err(Reason::Elevated));
    let card = transcript.record("私密", blocked).unwrap();
    assert_eq!(card.reason, Reason::Elevated);
    assert_eq!(transcript.clipboard(true, false), None);
    cards.add(card, 0);
    assert!(cards.copy_card(0, 1, |s| s == "私密"));
}

#[test]
fn failed_copy_keeps_card_and_allows_retry() {
    let mut cards = Cards::default();
    cards.add(
        Card {
            scope: CardScope::Standalone,
            possible_prefix: false,
            text: "保留".into(),
            reason: Reason::Unknown,
        },
        0,
    );
    assert!(!cards.copy_card(0, 1000, |_| false));
    cards.tick(3000, false);
    assert!(cards.copy_card(0, 3000, |s| s == "保留"));
    cards.tick(4600, false);
    assert!(cards.batch.is_empty());
    cards.reopen(5000);
    assert_eq!(cards.combined(), "保留")
}
