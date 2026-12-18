//! Bounded snapshots, including rich formats. Never use equality of the
//! clipboard text as evidence that we still own a temporary selection.
use super::*;
use std::{
    io::Read,
    thread,
    time::{Duration, Instant},
};
use wl_clipboard_rs::watch::{ClipboardEvent, Watcher};
use wl_clipboard_rs::{
    copy::{self, MimeSource, MimeType, Source},
    paste::{self, ClipboardType::Regular, Seat::Unspecified},
};
use x11rb::wrapper::ConnectionExt as _;
const LIMIT: usize = 16 * 1024 * 1024;
const SETTLE: Duration = Duration::from_millis(300);

pub(super) fn transaction(
    text: &str,
    valid: &dyn Fn() -> bool,
    send: impl FnOnce(&dyn Fn() -> bool) -> Result<(), Reason>,
) -> Result<(), Reason> {
    static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = SERIAL.try_lock().map_err(|_| Reason::Unsupported)?;
    if !valid() {
        return Err(Reason::Changed);
    }
    if wayland() {
        match types() {
            Ok(mimes) => return wayland_transaction(mimes, text, valid, send),
            // GNOME without data-control can use the XWayland clipboard
            // bridge. Keyboard injection always stays on the Portal.
            Err(paste::Error::MissingProtocol { .. }) => (),
            Err(_) => return Err(Reason::Unsupported),
        }
    }
    let mut x = Selection::snapshot().map_err(|_| Reason::Unsupported)?;
    if !valid() {
        return Err(Reason::Changed);
    }
    x.claim().map_err(|_| Reason::Unsupported)?;
    let current = || valid() && x.owns();
    // Serve requests while the portal is processing NotifyKeyboardKeycode.
    let done = std::sync::atomic::AtomicBool::new(false);
    let (result, read) = thread::scope(|scope| {
        let worker = scope.spawn(|| x.serve(Some((text, &done))).unwrap_or(false));
        let result = send(&current);
        done.store(true, std::sync::atomic::Ordering::Release);
        (result, worker.join().unwrap_or(false))
    });
    if x.owns() && !x.saved.is_empty() {
        thread::spawn(move || {
            let _ = x.serve(None);
        });
    }
    result?;
    if !read {
        return Err(Reason::Partial);
    }
    Ok(())
}

fn types() -> Result<Vec<String>, paste::Error> {
    match paste::get_mime_types_ordered(Regular, Unspecified) {
        Err(paste::Error::ClipboardEmpty) => Ok(vec![]),
        other => other,
    }
}
fn source(mime_type: MimeType, bytes: Vec<u8>) -> MimeSource {
    MimeSource {
        mime_type,
        source: Source::Bytes(bytes.into_boxed_slice()),
    }
}
fn snapshot(mimes: &[String]) -> Result<Vec<MimeSource>> {
    ensure!(mimes.len() <= 64, "剪贴板格式过多");
    let mut budget = LIMIT;
    let mut saved = Vec::new();
    if mimes.is_empty() {
        return Ok(saved);
    }
    // Read a single offer. Independent lookups can combine unrelated
    // selections if the user copies while another client is serving data.
    let mut watcher = Watcher::new(Regular.into(), Unspecified)?;
    let Some(ClipboardEvent::Changed {
        mime_types,
        mut offer,
        ..
    }) = watcher.next_event()?
    else {
        bail!("剪贴板已变化")
    };
    ensure!(mime_types == mimes, "剪贴板已变化");
    let deadline = Instant::now() + Duration::from_millis(550);
    let mut chunk = [0; 16384];
    for name in mimes {
        use rustix::fs::{OFlags, fcntl_getfl, fcntl_setfl};
        let mut pipe = offer.receive(name)?;
        fcntl_setfl(&pipe, fcntl_getfl(&pipe)? | OFlags::NONBLOCK)?;
        let mut bytes = Vec::new();
        loop {
            ensure!(Instant::now() < deadline, "读取超时");
            match pipe.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => {
                    ensure!(n <= budget, "剪贴板过大");
                    budget -= n;
                    bytes.extend_from_slice(&chunk[..n]);
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(2))
                }
                Err(e) => return Err(e.into()),
            }
        }
        saved.push(source(MimeType::Specific(name.clone()), bytes));
    }
    Ok(saved)
}
fn wayland_transaction(
    mimes: Vec<String>,
    text: &str,
    valid: &dyn Fn() -> bool,
    send: impl FnOnce(&dyn Fn() -> bool) -> Result<(), Reason>,
) -> Result<(), Reason> {
    let saved = snapshot(&mimes).map_err(|_| Reason::Unsupported)?;
    let marker = format!(
        "application/x-voice2text-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    );
    if types().ok().as_ref() != Some(&mimes) || !valid() {
        return Err(Reason::Changed);
    }
    copy::Options::new()
        .copy_multi(vec![
            source(MimeType::Text, text.as_bytes().to_vec()),
            source(MimeType::Specific(marker.clone()), vec![1]),
            source(
                MimeType::Specific("x-kde-passwordManagerHint".into()),
                b"secret".to_vec(),
            ),
        ])
        .map_err(|_| Reason::Unsupported)?;
    let ours = || types().is_ok_and(|t| t.contains(&marker));
    let result = send(&|| ours() && valid());
    if result.is_ok() || result == Err(Reason::Partial) {
        thread::sleep(SETTLE)
    }
    if ours() {
        let restored = if saved.is_empty() {
            copy::clear(copy::ClipboardType::Regular, copy::Seat::All)
        } else {
            let mut options = copy::Options::new();
            options.omit_additional_text_mime_types(true);
            options.copy_multi(saved)
        };
        restored.map_err(|_| Reason::Partial)?;
    }
    result
}

x11rb::atom_manager! {
    Atoms: AtomsCookie {
        CLIPBOARD, TARGETS, UTF8_STRING, TEXT, MULTIPLE, TIMESTAMP, SAVE_TARGETS, INCR, DELETE,
        UTF8: b"text/plain;charset=utf-8", UPPER:b"text/plain;charset=UTF-8", PLAIN: b"text/plain",
        HINT: b"x-kde-passwordManagerHint",
    }
}
struct Selection {
    c: RustConnection,
    window: Window,
    atoms: Atoms,
    previous: Window,
    saved: Vec<(Atom, GetPropertyReply)>,
}
impl Selection {
    fn snapshot() -> Result<Self> {
        let (c, screen) = x11rb::connect(None)?;
        let atoms = Atoms::new(&c)?.reply()?;
        let window = c.generate_id()?;
        c.create_window(
            0,
            window,
            c.setup().roots[screen].root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_ONLY,
            0,
            &CreateWindowAux::new(),
        )?
        .check()?;
        let previous = c.get_selection_owner(atoms.CLIPBOARD)?.reply()?.owner;
        let mut x = Self {
            c,
            window,
            atoms,
            previous,
            saved: vec![],
        };
        if previous != 0 {
            let deadline = Instant::now() + Duration::from_millis(550);
            let list = x.get(atoms.TARGETS, deadline)?;
            ensure!(list.value.len() <= 256, "剪贴板格式过多");
            let mut budget = LIMIT;
            for target in list.value32().context("未知格式")? {
                if [
                    atoms.TARGETS,
                    atoms.SAVE_TARGETS,
                    atoms.TIMESTAMP,
                    atoms.MULTIPLE,
                    atoms.DELETE,
                ]
                .contains(&target)
                {
                    continue;
                }
                // Some X11 clients advertise UTF8_STRING aliases but only
                // implement conversion to the canonical target.
                let data = match x.get(target, deadline) {
                    Err(_) if [atoms.UTF8, atoms.UPPER].contains(&target) => {
                        x.get(atoms.UTF8_STRING, deadline)?
                    }
                    other => other?,
                };
                ensure!(data.value.len() <= budget, "剪贴板过大");
                budget -= data.value.len();
                x.saved.push((target, data));
            }
            ensure!(!x.saved.is_empty(), "无法读取剪贴板");
        }
        Ok(x)
    }
    fn get(&self, target: Atom, deadline: Instant) -> Result<GetPropertyReply> {
        let a = self.atoms.CLIPBOARD;
        self.c
            .convert_selection(self.window, a, target, a, 0u32)?
            .check()?;
        loop {
            ensure!(Instant::now() < deadline, "读取超时");
            match self.c.poll_for_event()? {
                Some(XEvent::SelectionNotify(event)) => {
                    ensure!(event.property == a, "格式不可读");
                    let data = self
                        .c
                        .get_property(true, self.window, a, AtomEnum::ANY, 0, LIMIT as u32 / 4)?
                        .reply()?;
                    ensure!(
                        data.type_ != self.atoms.INCR && data.type_ != 0 && data.bytes_after == 0,
                        "不支持增量格式"
                    );
                    return Ok(data);
                }
                None => thread::sleep(Duration::from_millis(2)),
                _ => (),
            }
        }
    }
    fn owner(&self) -> Result<Window> {
        Ok(self
            .c
            .get_selection_owner(self.atoms.CLIPBOARD)?
            .reply()?
            .owner)
    }
    fn owns(&self) -> bool {
        self.owner().ok() == Some(self.window)
    }
    fn claim(&mut self) -> Result<()> {
        ensure!(self.owner()? == self.previous, "剪贴板已变化");
        self.c
            .set_selection_owner(self.window, self.atoms.CLIPBOARD, 0u32)?
            .check()?;
        ensure!(self.owns(), "未取得剪贴板");
        Ok(())
    }
    fn serve(&self, temp: Option<(&str, &std::sync::atomic::AtomicBool)>) -> Result<bool> {
        let mut read = false;
        let mut until = None;
        loop {
            if let Some((_, done)) = temp
                && done.load(std::sync::atomic::Ordering::Acquire)
                && Instant::now() >= *until.get_or_insert_with(|| Instant::now() + SETTLE)
            {
                break;
            }
            let event = if temp.is_some() {
                self.c.poll_for_event()?
            } else {
                Some(self.c.wait_for_event()?)
            };
            match event {
                Some(XEvent::SelectionClear(_)) => break,
                Some(XEvent::SelectionRequest(r)) => read |= self.reply(r, temp.map(|t| t.0))?,
                None => thread::sleep(Duration::from_millis(3)),
                _ => (),
            }
        }
        Ok(read)
    }
    fn reply(&self, r: SelectionRequestEvent, text: Option<&str>) -> Result<bool> {
        let a = self.atoms;
        let mut p = if r.property == 0 {
            r.target
        } else {
            r.property
        };
        let string = Atom::from(AtomEnum::STRING);
        let formats = [a.UTF8_STRING, a.UTF8, a.PLAIN, a.TEXT, string, a.HINT];
        let mut read = false;
        if r.target == a.TARGETS {
            let mut list = if text.is_some() {
                formats.to_vec()
            } else {
                self.saved.iter().map(|s| s.0).collect()
            };
            list.push(a.TARGETS);
            self.c
                .change_property32(PropMode::REPLACE, r.requestor, p, AtomEnum::ATOM, &list)?;
        } else if let Some(s) = text
            && formats.contains(&r.target)
        {
            read = r.target != a.HINT;
            self.c.change_property8(
                PropMode::REPLACE,
                r.requestor,
                p,
                r.target,
                if read { s.as_bytes() } else { b"secret" },
            )?;
        } else if text.is_none()
            && let Some((_, v)) = self.saved.iter().find(|v| v.0 == r.target)
        {
            self.c.change_property(
                PropMode::REPLACE,
                r.requestor,
                p,
                v.type_,
                v.format,
                v.value_len,
                &v.value,
            )?;
        } else {
            p = 0
        }
        self.c.send_event(
            false,
            r.requestor,
            EventMask::NO_EVENT,
            SelectionNotifyEvent {
                response_type: SELECTION_NOTIFY_EVENT,
                sequence: 0,
                time: r.time,
                requestor: r.requestor,
                selection: r.selection,
                target: r.target,
                property: p,
            },
        )?;
        self.c.flush()?;
        Ok(read)
    }
}

#[test]
#[ignore = "requires an isolated virtual KWin Wayland display"]
fn isolated_wayland_selection() -> Result<()> {
    // Never run this transaction against the caller's normal desktop.
    if std::env::var("WAYLAND_DISPLAY").as_deref() != Ok("voice2text-test") {
        eprintln!("Skipping clipboard transaction outside isolated KWin");
        return Ok(());
    }
    assert!(wayland());
    assert!(std::env::var_os("DISPLAY").is_none());
    let mut clip = arboard::Clipboard::new()?;
    clip.set_html("<b>原文</b>", Some("原文"))?;
    for change in [false, true] {
        let r = transaction("临时文字", &|| true, |valid| {
            assert!(valid());
            assert_eq!(clip.get_text().unwrap(), "临时文字");
            if change {
                clip.set_text("用户复制").unwrap();
            }
            Ok(())
        });
        assert_eq!(r, Ok(()));
        assert_eq!(clip.get_text()?, if change { "用户复制" } else { "原文" });
        if !change {
            assert_eq!(clip.get().html()?, "<b>原文</b>");
        }
    }
    Ok(())
}
