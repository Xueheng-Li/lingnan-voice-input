//! Bounded snapshots, including rich formats. Never use equality of the
//! clipboard text as evidence that we still own a temporary selection.
use super::*;
use std::{
    io::Read,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use wl_clipboard_rs::watch::{ClipboardEvent, Watcher};
use wl_clipboard_rs::{
    copy::{self, MimeSource, MimeType, Source},
    paste::{self, ClipboardType::Regular, Seat::Specific},
};
use x11rb::wrapper::ConnectionExt as _;
const LIMIT: usize = 16 * 1024 * 1024;
// One per paste. Never reuse evidence from a previous selection, even for
// identical text. The PID comes from the bound AT-SPI bus connection.
#[derive(Clone)]
pub(super) struct Transfer {
    pub pid: u32,
    started: Arc<AtomicBool>,
    sent: Arc<AtomicBool>,
}
impl Transfer {
    pub fn new(pid: u32) -> Self {
        Self {
            pid,
            started: Arc::default(),
            sent: Arc::default(),
        }
    }
    // Only requests observed from the V keydown onwards count.
    pub fn begin(&self) {
        self.started.store(true, Ordering::Release);
    }
    pub fn started(&self) -> bool {
        self.started.load(Ordering::Acquire)
    }
    pub fn complete(&self) {
        self.sent.store(true, Ordering::Release);
    }
    pub fn sent(&self) -> bool {
        self.sent.load(Ordering::Acquire)
    }
}
// Matching AT-SPI events are accepted only after the transfer. Require
// both proofs here too, even if an acknowledgement callback is replaced.
fn delivered(
    transfer: &Transfer,
    result: Result<(), Reason>,
    confirmed: impl FnOnce() -> bool,
) -> Result<(), Reason> {
    result?;
    if confirmed() && transfer.sent() {
        Ok(())
    } else {
        Err(Reason::Partial)
    }
}

// Verify the resource's real owner via XRes. An application-supplied
// _NET_WM_PID is insufficient, and GTK can read through a hidden XID.
fn client_pid(c: &RustConnection, client: Window) -> Option<u32> {
    use x11rb::protocol::res::{ClientIdMask, ClientIdSpec, ConnectionExt};
    let mask = ClientIdMask::LOCAL_CLIENT_PID;
    let reply = c
        .res_query_client_ids(&[ClientIdSpec { client, mask }])
        .ok()?
        .reply()
        .ok()?;
    let [id] = reply.ids.as_slice() else {
        return None;
    };
    (id.spec.mask == mask)
        .then(|| id.value.first().copied())
        .flatten()
}

pub(super) fn focused_client(pid: u32) -> Option<Window> {
    let (c, _) = x11rb::connect(None).ok()?;
    let focus = c.get_input_focus().ok()?.reply().ok()?.focus;
    (focus > 1 && client_pid(&c, focus) == Some(pid)).then_some(focus)
}

pub(super) fn transaction(
    transfer: &Transfer,
    text: &str,
    valid: &dyn Fn() -> bool,
    confirmed: impl FnOnce() -> bool,
    send: impl FnOnce(&dyn Fn() -> bool) -> Result<(), Reason>,
) -> Result<(), Reason> {
    static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = SERIAL.try_lock().map_err(|_| Reason::Unsupported)?;
    if !valid() {
        return Err(Reason::Changed);
    }
    // KWin proxies XWayland data-control reads, losing the receiver PID.
    // Keep the single-seat check, but serve matching X clients directly.
    // Keyboard dispatch remains on the portal regardless of selection type.
    let x_focus = if wayland() {
        let seat = seat::Seat::open().map_err(|_| Reason::Unsupported)?;
        let focus = focused_client(transfer.pid);
        if focus.is_none()
            && let Some(seat) = seat
        {
            return wayland_transaction(seat, transfer, text, valid, confirmed, send);
        }
        focus
    } else {
        None
    };
    let valid = || valid() && x_focus.is_none_or(|w| focused_client(transfer.pid) == Some(w));
    let mut x = Selection::snapshot().map_err(|_| Reason::Unsupported)?;
    if !valid() {
        return Err(Reason::Changed);
    }
    x.claim().map_err(|_| Reason::Unsupported)?;
    let current = || valid() && x.owns();
    // Serve requests while the portal is processing NotifyKeyboardKeycode.
    let done = AtomicBool::new(false);
    let result = thread::scope(|scope| {
        let worker = scope.spawn(|| x.serve(Some(text), Some((&done, transfer))));
        let result = delivered(transfer, send(&current), confirmed);
        done.store(true, Ordering::Release);
        let _ = worker.join();
        result
    });
    let keep = (result == Err(Reason::Partial)).then(|| text.to_owned());
    if x.owns() && (keep.is_some() || !x.saved.is_empty()) {
        thread::spawn(move || {
            let _ = x.serve(keep.as_deref(), None);
        });
    }
    result
}

pub(crate) fn write_wayland(text: &str) -> Result<bool> {
    let Some(seat) = seat::Seat::open()? else {
        return Ok(false);
    };
    let mut options = copy::Options::new();
    options.seat(copy::Seat::Specific(seat.name));
    options.copy(Source::Bytes(text.as_bytes().into()), MimeType::Text)?;
    Ok(true)
}

fn types(name: &str) -> Result<Vec<String>, paste::Error> {
    match paste::get_mime_types_ordered(Regular, Specific(name)) {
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
fn snapshot(name: &str, mimes: &[String]) -> Result<Vec<MimeSource>> {
    ensure!(mimes.len() <= 64, "剪贴板格式过多");
    let mut budget = LIMIT;
    let mut saved = Vec::new();
    if mimes.is_empty() {
        return Ok(saved);
    }
    // Read a single offer. Independent lookups can combine unrelated
    // selections if the user copies while another client is serving data.
    let mut watcher = Watcher::new(Regular.into(), Specific(name))?;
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
    mut seat: seat::Seat,
    transfer: &Transfer,
    text: &str,
    valid: &dyn Fn() -> bool,
    confirmed: impl FnOnce() -> bool,
    send: impl FnOnce(&dyn Fn() -> bool) -> Result<(), Reason>,
) -> Result<(), Reason> {
    let mimes = types(&seat.name).map_err(|_| Reason::Unsupported)?;
    let saved = snapshot(&seat.name, &mimes).map_err(|_| Reason::Unsupported)?;
    let marker = format!(
        "application/x-voice2text-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    );
    let owner = seat::Seat::open()
        .ok()
        .flatten()
        .filter(|s| s.name == seat.name)
        .ok_or(Reason::Unsupported)?;
    if !valid() || !seat.current(0) {
        return Err(Reason::Changed);
    }
    let scope = copy::Seat::Specific(seat.name.clone());
    owner
        .serve(transfer, &marker, text)
        .map_err(|_| Reason::Unsupported)?;
    let name = seat.name.clone();
    let seat = std::cell::RefCell::new(seat);
    let ours = || types(&name).is_ok_and(|t| t.contains(&marker)) && seat.borrow_mut().current(1);
    let result = delivered(transfer, send(&|| ours() && valid()), confirmed);
    if result != Err(Reason::Partial) && ours() {
        let restored = if saved.is_empty() {
            copy::clear(copy::ClipboardType::Regular, scope)
        } else {
            let mut options = copy::Options::new();
            options.seat(scope).omit_additional_text_mime_types(true);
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
    fn serve(&self, text: Option<&str>, active: Option<(&AtomicBool, &Transfer)>) -> Result<()> {
        while !active.is_some_and(|(d, _)| d.load(Ordering::Acquire)) {
            let event = if active.is_some() {
                self.c.poll_for_event()?
            } else {
                Some(self.c.wait_for_event()?)
            };
            match event {
                Some(XEvent::SelectionClear(_)) => break,
                Some(XEvent::SelectionRequest(r)) => {
                    self.reply(r, text, active.map(|(_, transfer)| transfer))?
                }
                None => thread::sleep(Duration::from_millis(3)),
                _ => (),
            }
        }
        Ok(())
    }
    fn reply(
        &self,
        r: SelectionRequestEvent,
        text: Option<&str>,
        transfer: Option<&Transfer>,
    ) -> Result<()> {
        // Only serve conversions routed by the server for this selection.
        if r.response_type != SELECTION_REQUEST_EVENT
            || r.owner != self.window
            || r.selection != self.atoms.CLIPBOARD
        {
            return Ok(());
        }
        let a = self.atoms;
        let mut p = if r.property == 0 {
            r.target
        } else {
            r.property
        };
        let string = Atom::from(AtomEnum::STRING);
        let formats = [a.UTF8_STRING, a.UTF8, a.PLAIN, a.TEXT, string, a.HINT];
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
            let read = r.target != a.HINT;
            let transfer = transfer
                .filter(|t| t.started() && read && client_pid(&self.c, r.requestor) == Some(t.pid));
            self.c
                .change_property8(
                    PropMode::REPLACE,
                    r.requestor,
                    p,
                    r.target,
                    if read { s.as_bytes() } else { b"secret" },
                )?
                .check()?;
            // The server has placed these bytes on the requestor. Arm before
            // SelectionNotify allows that client to process the paste.
            if let Some(t) = transfer {
                t.complete();
            }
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
        Ok(())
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
    // The offer identity must change even if both versions offer HTML/text.
    let checked = std::cell::Cell::new(false);
    let result = transaction(
        &Transfer::new(std::process::id()),
        "跳过",
        &|| {
            if checked.replace(true) {
                arboard::Clipboard::new()
                    .unwrap()
                    .set_html("<b>更新</b>", Some("更新"))
                    .unwrap();
            }
            true
        },
        || false,
        |_| panic!("must not replace a newer offer"),
    );
    assert_eq!(result, Err(Reason::Changed));
    assert_eq!(clip.get_text()?, "更新");
    clip.set_html("<b>原文</b>", Some("原文"))?;
    for change in [false, true] {
        let transfer = Transfer::new(std::process::id());
        let r = transaction(
            &transfer,
            "临时文字",
            &|| true,
            || {
                if !change {
                    thread::sleep(Duration::from_millis(500));
                    assert_eq!(
                        arboard::Clipboard::new().unwrap().get_text().unwrap(),
                        "临时文字"
                    );
                }
                true
            },
            |valid| {
                assert!(valid());
                transfer.begin();
                assert!(!transfer.sent());
                assert_eq!(clip.get_text().unwrap(), "临时文字");
                assert!(transfer.sent());
                if change {
                    clip.set_text("用户复制").unwrap();
                }
                Ok(())
            },
        );
        assert_eq!(r, Ok(()));
        assert_eq!(clip.get_text()?, if change { "用户复制" } else { "原文" });
        if !change {
            assert_eq!(clip.get().html()?, "<b>原文</b>");
        }
    }
    let unrelated = Transfer::new(u32::MAX);
    let result = transaction(
        &unrelated,
        "未确认",
        &|| true,
        || true,
        |valid| {
            assert!(valid());
            unrelated.begin();
            assert_eq!(clip.get_text().unwrap(), "未确认");
            Ok(())
        },
    );
    assert_eq!(result, Err(Reason::Partial));
    assert!(!unrelated.sent());
    assert_eq!(clip.get_text()?, "未确认");
    Ok(())
}

#[test]
#[ignore = "requires an isolated virtual KWin display with XWayland"]
fn isolated_xwayland_selection() -> Result<()> {
    if std::env::var("WAYLAND_DISPLAY").as_deref() != Ok("voice2text-xwayland-test") {
        return Ok(());
    }
    assert!(wayland() && seat::Seat::open()?.is_some());
    let reader = Selection::snapshot()?;
    let c = &reader.c;
    let window = c.generate_id()?;
    c.create_window(
        0,
        window,
        c.setup().roots[0].root,
        0,
        0,
        200,
        100,
        0,
        WindowClass::INPUT_OUTPUT,
        0,
        &CreateWindowAux::new(),
    )?
    .check()?;
    c.map_window(window)?.check()?;
    let until = Instant::now() + Duration::from_secs(2);
    let pid = std::process::id();
    while focused_client(pid) != Some(window) {
        ensure!(Instant::now() < until, "XWayland focus unavailable");
        thread::sleep(Duration::from_millis(20));
    }
    for _ in 0..3 {
        let transfer = Transfer::new(pid);
        let result = transaction(
            &transfer,
            "正文",
            &|| true,
            || transfer.sent(),
            |valid| {
                assert!(valid());
                // Stand in for portal V keydown and an X application's hidden
                // reader window. KWin must not be mistaken for that reader.
                transfer.begin();
                let data = reader
                    .get(
                        reader.atoms.UTF8_STRING,
                        Instant::now() + Duration::from_secs(1),
                    )
                    .unwrap();
                assert_eq!(data.value, "正文".as_bytes());
                Ok(())
            },
        );
        assert_eq!(result, Ok(()));
    }
    Ok(())
}

#[test]
fn dispatch_or_read_alone_never_authorizes_restore() {
    let transfer = Transfer::new(std::process::id());
    transfer.begin();
    assert_eq!(delivered(&transfer, Ok(()), || true), Err(Reason::Partial));
    transfer.complete();
    assert_eq!(delivered(&transfer, Ok(()), || false), Err(Reason::Partial));
    assert_eq!(
        delivered(&transfer, Err(Reason::Partial), || true),
        Err(Reason::Partial)
    );
    assert_eq!(delivered(&transfer, Ok(()), || true), Ok(()));
}

#[cfg(test)]
pub(super) fn targets_without_consumption() -> Result<()> {
    let reader = Selection::snapshot()?;
    let transfer = Transfer::new(std::process::id());
    let result = transaction(
        &transfer,
        "仍在粘贴",
        &|| true,
        || transfer.sent(),
        |_| {
            transfer.begin();
            reader
                .get(
                    reader.atoms.TARGETS,
                    Instant::now() + Duration::from_millis(500),
                )
                .map_err(|_| Reason::Unsupported)?;
            Ok(())
        },
    );
    assert_eq!(result, Err(Reason::Partial));
    assert_eq!(arboard::Clipboard::new()?.get_text()?, "仍在粘贴");
    Ok(())
}
