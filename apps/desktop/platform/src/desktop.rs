use anyhow::Result;
use lingnan_core::insertion::{Bound, Reason, Target, check};
use std::time::Duration;

pub trait Desktop {
    fn target(&self) -> Bound;
    fn insert(&self, bound: Bound, text: &str) -> Bound;
    fn enter(&self, bound: Bound) -> Bound;
}
#[derive(Debug, Copy, Clone)]
pub enum Event {
    Toggle,
    Cancel,
    Copy,
    Review,
    Previous,
    Next,
    Quit,
}
pub type Events = tokio::sync::mpsc::Sender<Event>;

#[derive(Default)]
pub struct Clipboard(Option<arboard::Clipboard>);
impl Clipboard {
    pub fn write(&mut self, text: &str) -> Result<()> {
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
    check(bound, channel.target())?;
    channel.paste(target)?;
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
    for (changed, read, want) in [
        (true, true, "user"),
        (false, true, "old"),
        (false, false, "dictation"),
    ] {
        let mut f = Fake {
            changed,
            read,
            text: "old".into(),
        };
        let t = f.target();
        assert_eq!(paste(&mut f, t, "dictation").is_ok(), read);
        assert_eq!(f.text, want)
    }
}
