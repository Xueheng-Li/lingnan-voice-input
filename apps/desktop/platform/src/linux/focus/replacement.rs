//! Gecko can report just the differences when replacing selected text.
//! Only consider this in addition to a single drained direct pipe. Check
//! the edit coordinates without requesting field names or contents.
use super::*;
const TEXT: &str = "org.a11y.atspi.Text";

#[derive(Clone, Copy)]
pub(super) struct Span {
    caret: i32,
    count: i32,
}
async fn property(c: &Connection, n: &Node, name: &str) -> Result<i32> {
    let value: OwnedValue = c
        .call_method(
            Some(n.0.as_str()),
            &n.1,
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &(TEXT, name),
        )
        .await?
        .body()
        .deserialize()?;
    Ok(i32::try_from(value)?)
}
impl Span {
    pub async fn applied(self, c: &Connection, n: &Node) -> Result<bool> {
        Ok(verify(c, n).await?.is_ok()
            && property(c, n, "CaretOffset").await? == self.caret
            && property(c, n, "CharacterCount").await? == self.count)
    }
}

pub(super) struct Replacement {
    span: Span,
    start: i32,
    next: i32,
    first: Option<Sequence>,
    last: Option<Sequence>,
    valid: bool,
}

impl Replacement {
    pub async fn capture(c: &Connection, n: &Node, text: &str) -> Result<Self> {
        let (start, end): (i32, i32) = c
            .call_method(
                Some(n.0.as_str()),
                &n.1,
                Some(TEXT),
                "GetSelection",
                &(0i32,),
            )
            .await?
            .body()
            .deserialize()?;
        let count = property(c, n, "CharacterCount").await?;
        ensure!(0 <= start && start < end && end <= count, "无选区");
        let caret = start
            .checked_add(i32::try_from(text.chars().count())?)
            .context("选区越界")?;
        let count = caret.checked_add(count - end).context("选区越界")?;
        Ok(Self {
            span: Span { caret, count },
            start,
            next: start,
            first: None,
            last: None,
            valid: true,
        })
    }
    pub fn observe(&mut self, msg: &zbus::Message, expected: &str) {
        let Ok((kind, at, len, value)) = msg
            .body()
            .deserialize_unchecked::<(String, i32, i32, OwnedValue)>()
        else {
            self.valid = false;
            return;
        };
        if !kind.starts_with("insert") {
            return;
        }
        self.first.get_or_insert(msg.recv_position());
        self.last = Some(msg.recv_position());
        let fragment = <&str>::try_from(&value).unwrap_or_default();
        self.fragment(expected, at, len, fragment);
    }
    fn fragment(&mut self, expected: &str, at: i32, len: i32, fragment: &str) {
        self.valid &= at >= self.next
            && len > 0
            && at
                .checked_add(len)
                .is_some_and(|end| end <= self.span.caret)
            && fragment.chars().count() == len as usize
            && expected
                .chars()
                .skip(at.saturating_sub(self.start) as usize)
                .take(len as usize)
                .eq(fragment.chars());
        self.next = at.saturating_add(len);
    }
    pub fn span(&self, begin: Sequence, end: Sequence) -> Option<Span> {
        (self.valid && begin < self.first? && self.last? < end).then_some(self.span)
    }
}

#[test]
fn diffs_must_match_the_new_selection_in_order() {
    let delta = || Replacement {
        span: Span {
            caret: 9,
            count: 15,
        },
        start: 4,
        next: 4,
        first: None,
        last: None,
        valid: true,
    };
    let text = "审校A2终";
    let mut edit = delta();
    edit.fragment(text, 4, 2, "审校");
    edit.fragment(text, 7, 2, "2终");
    assert!(edit.valid);
    edit.fragment(text, 7, 2, "2终");
    assert!(!edit.valid);
    for (at, len, part) in [
        (3, 1, "审"),
        (4, 2, "审"),
        (7, 1, "1"),
        (9, 1, "终"),
        (7, 0, ""),
    ] {
        let mut edit = delta();
        edit.fragment(text, at, len, part);
        assert!(!edit.valid);
    }
}
