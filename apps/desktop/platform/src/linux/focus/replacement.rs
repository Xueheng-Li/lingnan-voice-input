//! Only query offsets, never field values. A matching suffix and the right
//! character count cannot establish the contents of an unreported gap.
use super::*;
const TEXT: &str = "org.a11y.atspi.Text";
const EDIT: &str = "org.a11y.atspi.EditableText";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Replacement {
    start: i32,
    end: i32,
    count: i32,
    len: i32,
}

async fn property(c: &Connection, n: &Node, key: &str) -> Result<i32> {
    let value: OwnedValue = c
        .call_method(
            Some(n.0.as_str()),
            &n.1,
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &(TEXT, key),
        )
        .await?
        .body()
        .deserialize()?;
    Ok(i32::try_from(value)?)
}

impl Replacement {
    pub async fn capture(c: &Connection, n: &Node, text: &str) -> Result<Self> {
        let count = property(c, n, "CharacterCount").await?;
        let selections: i32 = c
            .call_method(Some(n.0.as_str()), &n.1, Some(TEXT), "GetNSelections", &())
            .await?
            .body()
            .deserialize()?;
        let (start, end) = match selections {
            0 => {
                let caret = property(c, n, "CaretOffset").await?;
                (caret, caret)
            }
            1 => c
                .call_method(
                    Some(n.0.as_str()),
                    &n.1,
                    Some(TEXT),
                    "GetSelection",
                    &(0i32,),
                )
                .await?
                .body()
                .deserialize()?,
            _ => anyhow::bail!("无法确定选区"),
        };
        let len = i32::try_from(text.chars().count())?;
        ensure!(
            0 <= start
                && start <= end
                && end <= count
                && len > 0
                && count.checked_add(len).is_some(),
            "文本范围无效"
        );
        Ok(Self {
            start,
            end,
            count,
            len,
        })
    }
    pub fn whole(self) -> bool {
        self.start == 0 && self.end == self.count
    }
    pub fn direct(self) -> bool {
        self.start == self.end || self.whole()
    }
    pub fn covers(self, at: i32, len: i32) -> bool {
        at == self.start && len == self.len
    }
    pub async fn applied(self, c: &Connection, n: &Node) -> Result<bool> {
        Ok(
            property(c, n, "CaretOffset").await? == self.start + self.len
                && property(c, n, "CharacterCount").await?
                    == self.count - (self.end - self.start) + self.len,
        )
    }
    // On a compositor without a verifiable clipboard reader, address GTK4's
    // editable widget directly. No intermediate delete or global selection.
    pub async fn apply(
        self,
        c: &Connection,
        n: &Node,
        text: &str,
        generation: usize,
        deadline: std::time::Instant,
    ) -> Result<bool> {
        ensure!(
            Self::capture(c, n, text).await? == self && verify(c, n).await?.is_ok(),
            "选区已变化"
        );
        ensure!(
            std::time::Instant::now() < deadline
                && CURRENT.lock().unwrap().portal(generation).is_ok(),
            "焦点已过期"
        );
        let dest = Some(n.0.as_str());
        let reply = if self.start == self.end {
            // GtkTextBuffer expects a UTF-8 byte length.
            c.call_method(
                dest,
                &n.1,
                Some(EDIT),
                "InsertText",
                &(self.start, text, i32::try_from(text.len())?),
            )
            .await?
        } else {
            ensure!(self.whole(), "无法原子替换部分选区");
            c.call_method(dest, &n.1, Some(EDIT), "SetTextContents", &(text,))
                .await?
        };
        Ok(reply.body().deserialize()?)
    }
}

// Gecko emits only changed runs. Prove each skipped character from our
// own previous, continuously monitored whole-field insertion. Never query
// the widget for existing text or retain the contents of deletion events.
pub(super) struct Diff {
    old: Vec<char>,
    new: Vec<char>,
    from: usize,
    to: usize,
}
impl Diff {
    pub fn new(edit: Replacement, old: &str, expected: &str) -> Option<Self> {
        if !edit.whole() || old.chars().count() != edit.count as usize {
            return None;
        }
        Some(Self {
            old: old.chars().collect(),
            new: expected.chars().collect(),
            from: 0,
            to: 0,
        })
    }
    pub fn change(&mut self, kind: &str, at: i32, len: i32, data: &str) -> Option<bool> {
        let at = usize::try_from(at).ok()?;
        let gap = at.checked_sub(self.to)?;
        let len = usize::try_from(len).ok().filter(|n| *n > 0)?;
        let start = self.from.checked_add(gap)?;
        if self.old.get(self.from..start)? != self.new.get(self.to..at)? {
            return None;
        }
        self.from = start;
        self.to = at;
        if kind.starts_with("delete") {
            self.from = start.checked_add(len)?;
            self.old
                .get(start..self.from)?
                .iter()
                .copied()
                .eq(data.chars())
                .then_some(false)
        } else if kind.starts_with("insert") {
            self.to = at.checked_add(len)?;
            self.new
                .get(at..self.to)?
                .iter()
                .copied()
                .eq(data.chars())
                .then_some(self.old[self.from..] == self.new[self.to..])
        } else {
            None
        }
    }
}

#[test]
fn differences_require_known_unchanged_characters_and_exact_deletions() {
    let edit = Replacement {
        start: 0,
        end: 4,
        count: 4,
        len: 4,
    };
    let diff = |s| Diff::new(edit, s, "abc。").unwrap();
    assert_eq!(diff("错错错错").change("delete", 3, 1, "错"), None);
    assert_eq!(diff("abc错").change("delete", 3, 1, "x"), None);
    let mut valid = diff("abc错");
    assert_eq!(valid.change("delete", 3, 1, "错"), Some(false));
    assert_eq!(valid.change("insert", 3, 1, "。"), Some(true));
    assert_eq!(valid.change("insert", 3, 1, "。"), None);
    let mut hole = diff("xx错错");
    assert_eq!(hole.change("delete", 0, 2, "xx"), Some(false));
    assert_eq!(hole.change("insert", 0, 2, "ab"), Some(false));
    assert_eq!(hole.change("insert", 3, 1, "。"), None);
}

#[test]
fn direct_edit_never_deletes_a_partial_selection() {
    let selection = Replacement {
        start: 1,
        end: 3,
        count: 4,
        len: 2,
    };
    assert!(!selection.direct());
    assert!(
        Replacement {
            end: 1,
            ..selection
        }
        .direct()
    );
    assert!(
        Replacement {
            start: 0,
            end: 4,
            ..selection
        }
        .direct()
    );
}

#[test]
fn full_range_required_even_when_the_last_character_matches() {
    let edit = Replacement {
        start: 0,
        end: 41,
        count: 41,
        len: 41,
    };
    assert!(!edit.covers(40, 1));
    assert!(!edit.covers(0, 40));
    assert!(edit.covers(0, 41));
}
