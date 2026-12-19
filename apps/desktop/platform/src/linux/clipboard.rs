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
const READ_WINDOW: Duration = Duration::from_millis(1100);
const LIMIT: usize = 16 * 1024 * 1024;
// One per paste. Never reuse evidence from a previous selection, even for
// identical text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Reader {
    Target,
}

#[derive(Default)]
struct Conversion {
    reader: std::sync::Mutex<Option<Reader>>,
    ready: std::sync::Condvar,
    pipe: std::sync::OnceLock<std::sync::Mutex<Option<bool>>>,
}

#[derive(Clone)]
pub(super) struct Transfer {
    pub pid: u32,
    pub monitor: Arc<std::sync::OnceLock<focus::Monitor>>,
    started: Arc<std::sync::OnceLock<Instant>>,
    conversion: Arc<Conversion>,
}
impl Transfer {
    pub fn new(pid: u32) -> Self {
        Self {
            pid,
            monitor: Arc::default(),
            started: Arc::default(),
            conversion: Arc::default(),
        }
    }
    // Only requests observed from the V keydown onwards count.
    pub fn begin(&self) {
        self.started.get_or_init(Instant::now);
    }
    pub fn started(&self) -> bool {
        self.started.get().is_some()
    }
    pub fn remaining(&self) -> Duration {
        self.started
            .get()
            .map_or(Duration::ZERO, |t| READ_WINDOW.saturating_sub(t.elapsed()))
    }
    pub fn serving(&self) -> bool {
        !self.remaining().is_zero()
    }
    pub fn complete(&self, reader: Reader) {
        self.conversion.reader.lock().unwrap().get_or_insert(reader);
        self.conversion.ready.notify_one();
    }
    pub fn target_read(&self) -> bool {
        *self.conversion.reader.lock().unwrap() == Some(Reader::Target)
    }
    pub fn watch_pipe(&self) {
        self.conversion.pipe.get_or_init(Default::default);
    }
    pub fn record_pipe(&self, drained: impl FnOnce() -> bool) {
        if let Some(receipt) = self.conversion.pipe.get() {
            let mut state = receipt.lock().unwrap();
            // Any second conversion makes the first a potential prefetch.
            *state = Some(state.is_none() && drained());
        }
    }
    // X11 uses XRes and SelectionNotify. Only native Wayland uses
    // a pipe, and only Gecko requires proof that it drained before EOF.
    pub fn pipe_verified(&self) -> bool {
        self.conversion
            .pipe
            .get()
            .is_none_or(|r| *r.lock().unwrap() == Some(true))
    }
    fn wait_for_reader(&self) -> Option<Reader> {
        let left = self.remaining();
        let state = self.conversion.reader.lock().unwrap();
        let (reader, _) = self
            .conversion
            .ready
            .wait_timeout_while(state, left, |r| r.is_none())
            .unwrap();
        *reader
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

// Also stop scoped workers if a caller unwinds during dispatch.
struct StopServing<'a>(&'a AtomicBool);
impl Drop for StopServing<'_> {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

// Only confirmed consumption or a transaction that never dispatched may
// replace the temporary selection with the user's old (possibly private) data.
fn may_restore(transfer: &Transfer, result: Result<(), Reason>) -> bool {
    (result.is_ok() && !transfer.monitor.get().is_some_and(focus::Monitor::web))
        || (!transfer.started() && result != Err(Reason::Partial))
}

fn delivery(
    transfer: &Transfer,
    result: Result<(), Reason>,
    confirmed: impl FnOnce() -> bool,
    portal: bool,
) -> Result<(), Reason> {
    result?;
    let confirmed = confirmed();
    let receipt = confirmed && transfer.target_read();
    if !portal {
        return receipt.then_some(()).ok_or(Reason::Partial);
    }
    let reader = transfer.wait_for_reader();
    eprintln!("[Wayland] clipboard_reader={reader:?} receipt={receipt}");
    match reader {
        Some(_) if receipt => Ok(()),
        Some(Reader::Target) => Err(Reason::Unverified),
        None => Err(Reason::Partial),
    }
}

pub(super) fn transaction(
    transfer: &Transfer,
    text: &str,
    valid: &(dyn Fn() -> bool + Sync),
    confirmed: impl FnOnce() -> bool,
    send: impl FnOnce(&dyn Fn() -> bool) -> Result<(), Reason>,
) -> Result<(), Reason> {
    static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard = SERIAL.try_lock().map_err(|_| Reason::Unsupported)?;
    if !valid() {
        return Err(Reason::Changed);
    }
    let portal = wayland();
    if transfer.pid == 0 {
        return Err(Reason::Unknown);
    }
    // XWayland hides the X requestor behind the compositor's Wayland
    // pipe. Serve a focused X client directly, checking XRes on every read.
    let x_focus = portal.then(|| focused_client(transfer.pid)).flatten();
    if portal
        && let Some(seat) = seat::Seat::open().map_err(|_| Reason::Unsupported)?
        && x_focus.is_none()
    {
        return wayland_transaction(seat, transfer, text, valid, confirmed, send);
    }
    x_transaction(transfer, text, valid, confirmed, send, x_focus)
}

pub(super) fn x_transaction(
    transfer: &Transfer,
    text: &str,
    valid: &(dyn Fn() -> bool + Sync),
    confirmed: impl FnOnce() -> bool,
    send: impl FnOnce(&dyn Fn() -> bool) -> Result<(), Reason>,
    x_focus: Option<Window>,
) -> Result<(), Reason> {
    let portal = wayland();
    // Never entrust a draft to an XWayland proxy. XRes identifies the
    // compositor, not the Wayland client that will ultimately read it.
    if portal && x_focus.is_none() {
        let monitor = transfer.monitor.get().ok_or(Reason::Unknown)?;
        monitor.insert_direct(transfer, text, valid)?;
        return (confirmed() && valid())
            .then_some(())
            .ok_or(Reason::Unverified);
    }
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
        let offer = Offer {
            text,
            transfer,
            done: &done,
            valid: &current,
        };
        let x_ref = &x;
        let worker = scope.spawn(move || x_ref.serve(Some(&offer)));
        let stop = StopServing(&done);
        let result = delivery(transfer, send(&current), confirmed, portal);
        drop(stop);
        let _ = worker.join();
        result
    });
    // Never leave an unconfirmed draft globally readable. Drop ownership
    // instead of substituting the old clipboard under a delayed paste.
    if may_restore(transfer, result) && x.owns() && !x.saved.is_empty() {
        thread::spawn(move || {
            let _ = x.serve(None);
        });
    }
    result
}

// A missing socket and a compositor without data-control both allow
// explicit recovery. Leave arboard (including X11 ownership) to the caller.
pub(crate) fn copy_explicit(text: &str) -> bool {
    matches!(write_wayland(text), Ok(true))
        || (std::env::var("XDG_CURRENT_DESKTOP")
            .is_ok_and(|names| names.split(':').any(|n| n.eq_ignore_ascii_case("KDE")))
            && write_klipper(text).is_ok())
}

fn write_klipper(text: &str) -> Result<()> {
    async fn send(text: &str) -> zbus::Result<()> {
        zbus::Connection::session()
            .await?
            .call_method(
                Some("org.kde.klipper"),
                "/klipper",
                Some("org.kde.klipper.klipper"),
                "setClipboardContents",
                &(text,),
            )
            .await?;
        Ok(())
    }

    // Called from both the GUI and Tokio. Bound session bus latency and
    // keep private text out of child-process arguments.
    thread::scope(|scope| {
        scope
            .spawn(|| -> Result<()> {
                tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()?
                    .block_on(async {
                        tokio::time::timeout(Duration::from_millis(500), send(text)).await??;
                        Ok(())
                    })
            })
            .join()
            .map_err(|_| anyhow::anyhow!("Klipper 不可用"))?
    })
}

#[test]
fn missing_socket_reaches_arboard_only_for_explicit_copy() -> Result<()> {
    // Never modify process-wide environment or the user's real clipboard.
    if std::env::var_os("LINGNAN_COPY_TEST_CHILD").is_none() {
        let dir = tempfile::tempdir()?;
        let output = std::process::Command::new(std::env::current_exe()?)
            .args([
                "--exact",
                "linux::clipboard::missing_socket_reaches_arboard_only_for_explicit_copy",
                "--nocapture",
            ])
            .env("LINGNAN_COPY_TEST_CHILD", "1")
            .env("XDG_RUNTIME_DIR", dir.path())
            .env("XDG_SESSION_TYPE", "wayland")
            .env("WAYLAND_DISPLAY", "nonexistent-wayland-socket")
            .env_remove("WAYLAND_SOCKET")
            .env_remove("DISPLAY")
            .env("XDG_CURRENT_DESKTOP", "KDE")
            .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/dev/null")
            .output()?;
        let log = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "{log}");
        assert!(log.contains("wayland_socket_missing"));
        assert!(!log.contains("private-draft"));
        return Ok(());
    }
    let mut clipboard = crate::desktop::Clipboard::default();
    let automatic = clipboard.write("private-draft").unwrap_err();
    assert!(automatic.is::<wayland_client::ConnectError>());
    let manual = clipboard.write_explicit("private-draft").unwrap_err();
    assert!(manual.is::<arboard::Error>(), "{manual}");
    Ok(())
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
    valid: &(dyn Fn() -> bool + Sync),
    confirmed: impl FnOnce() -> bool,
    send: impl FnOnce(&dyn Fn() -> bool) -> Result<(), Reason>,
) -> Result<(), Reason> {
    if transfer.monitor.get().is_some_and(focus::Monitor::web) {
        transfer.watch_pipe();
    }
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
    let mut serve = owner
        .serve(transfer, &marker)
        .map_err(|_| Reason::Unsupported)?;
    let name = seat.name.clone();
    // Keep the source alive until restoration, but never serve after stop.
    let seat = std::cell::RefCell::new(seat);
    let ours = || types(&name).is_ok_and(|t| t.contains(&marker)) && seat.borrow_mut().current(1);
    let done = AtomicBool::new(false);
    let result = thread::scope(|scope| {
        scope.spawn(|| {
            let current =
                || !done.load(Ordering::Acquire) && valid() && !done.load(Ordering::Acquire);
            while !done.load(Ordering::Acquire) && serve(text, &current).is_ok() {
                thread::sleep(Duration::from_millis(3));
            }
        });
        let _stop = StopServing(&done);
        delivery(transfer, send(&|| ours() && valid()), confirmed, true)
    });
    if may_restore(transfer, result) && ours() {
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
struct Offer<'a> {
    transfer: &'a Transfer,
    text: &'a str,
    done: &'a AtomicBool,
    valid: &'a (dyn Fn() -> bool + Sync),
}
impl Offer<'_> {
    fn reader(&self, pid: impl FnOnce() -> Option<u32>) -> Option<Reader> {
        if !self.transfer.serving() || self.done.load(Ordering::Acquire) {
            return None;
        }
        let pid = pid()?;
        let reader = if pid == self.transfer.pid {
            Reader::Target
        } else {
            return None;
        };
        ((self.valid)() && self.transfer.serving() && !self.done.load(Ordering::Acquire))
            .then_some(reader)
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
    fn open() -> Result<Self> {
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
        Ok(Self {
            c,
            window,
            atoms,
            previous,
            saved: vec![],
        })
    }
    fn snapshot() -> Result<Self> {
        let mut x = Self::open()?;
        let atoms = x.atoms;
        if x.previous != 0 {
            let deadline = Instant::now() + Duration::from_millis(550);
            let list = x.get(atoms.TARGETS, deadline)?;
            ensure!(list.value.len() <= 256, "剪贴板格式过多");
            let mut budget = LIMIT;
            // KWin sometimes advertises an unreadable legacy STRING alias.
            // Only tolerate that if UTF8_STRING was actually saved.
            let mut missing_string = false;
            for target in list.value32().context("未知格式")? {
                if x.saved.iter().any(|(a, _)| *a == target) {
                    continue;
                }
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
                    Err(_) if target == Atom::from(AtomEnum::STRING) && wayland() => {
                        missing_string = true;
                        continue;
                    }
                    Err(_) if [atoms.UTF8, atoms.UPPER].contains(&target) => {
                        x.get(atoms.UTF8_STRING, deadline)?
                    }
                    other => other?,
                };
                ensure!(data.value.len() <= budget, "剪贴板过大");
                budget -= data.value.len();
                x.saved.push((target, data));
            }
            ensure!(
                !x.saved.is_empty()
                    && (!missing_string || x.saved.iter().any(|(a, _)| *a == atoms.UTF8_STRING)),
                "无法读取剪贴板"
            );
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
    fn serve(&self, offer: Option<&Offer<'_>>) -> Result<()> {
        while !offer.is_some_and(|o| o.done.load(Ordering::Acquire)) {
            let event = if offer.is_some() {
                self.c.poll_for_event()?
            } else {
                Some(self.c.wait_for_event()?)
            };
            match event {
                Some(XEvent::SelectionClear(_)) => break,
                Some(XEvent::SelectionRequest(r)) => self.reply(r, offer)?,
                None => thread::sleep(Duration::from_millis(3)),
                _ => (),
            }
        }
        Ok(())
    }
    fn reply(&self, r: SelectionRequestEvent, offer: Option<&Offer<'_>>) -> Result<()> {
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
        let mut handoff = None;
        let string = Atom::from(AtomEnum::STRING);
        let formats = [a.UTF8_STRING, a.UTF8, a.PLAIN, a.TEXT, string, a.HINT];
        if r.target == a.TARGETS {
            let mut list = if offer.is_some() {
                formats.to_vec()
            } else {
                self.saved.iter().map(|s| s.0).collect()
            };
            list.push(a.TARGETS);
            self.c
                .change_property32(PropMode::REPLACE, r.requestor, p, AtomEnum::ATOM, &list)?;
        } else if let Some(offer) = offer
            && formats.contains(&r.target)
        {
            if r.target == a.HINT {
                self.c
                    .change_property8(PropMode::REPLACE, r.requestor, p, r.target, b"secret")?
                    .check()?;
            } else if let Some(reader) = offer.reader(|| client_pid(&self.c, r.requestor)) {
                self.c
                    .change_property8(
                        PropMode::REPLACE,
                        r.requestor,
                        p,
                        r.target,
                        offer.text.as_bytes(),
                    )?
                    .check()?;
                handoff = offer.transfer.monitor.get().and_then(focus::Monitor::begin);
                offer.transfer.complete(reader);
            } else {
                p = 0;
            }
        } else if offer.is_none()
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
        if let Some(handoff) = handoff {
            handoff.finish();
        }
        Ok(())
    }
}

#[cfg(test)]
pub(super) fn x_observer_denied() -> Result<()> {
    let x = Selection::open()?;
    ensure!(
        x.get(
            x.atoms.UTF8_STRING,
            Instant::now() + Duration::from_millis(250)
        )
        .is_err(),
        "非目标读取成功"
    );
    Ok(())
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
    let checked = AtomicBool::new(false);
    let result = transaction(
        &Transfer::new(std::process::id()),
        "跳过",
        &|| {
            if checked.swap(true, Ordering::AcqRel) {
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
            || transfer.target_read(),
            |valid| {
                assert!(valid());
                transfer.begin();
                assert!(!transfer.target_read());
                assert_eq!(clip.get_text().unwrap(), "临时文字");
                assert!(transfer.target_read());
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
            assert!(!clip.get_text().is_ok_and(|s| s == "未确认"));
            Ok(())
        },
    );
    assert_eq!(result, Err(Reason::Partial));
    assert!(!unrelated.target_read());
    assert!(!clip.get_text().is_ok_and(|s| s == "用户复制"));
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
    // A pre-dispatch conversion and a request after the target changed
    // must both be denied, including when the requestor PID is correct.
    let transfer = Transfer::new(pid);
    let focused = AtomicBool::new(true);
    let read = || {
        reader.get(
            reader.atoms.UTF8_STRING,
            Instant::now() + Duration::from_secs(1),
        )
    };
    let result = transaction(
        &transfer,
        "拒绝",
        &|| focused.load(Ordering::Acquire),
        || true,
        |valid| {
            assert!(valid());
            assert!(!read().is_ok_and(|data| !data.value.is_empty()));
            transfer.begin();
            focused.store(false, Ordering::Release);
            assert!(!read().is_ok_and(|data| !data.value.is_empty()));
            Ok(())
        },
    );
    assert_eq!(result, Err(Reason::Partial));
    assert!(!transfer.target_read());
    assert!(!read().is_ok_and(|data| !data.value.is_empty()));
    for _ in 0..3 {
        let transfer = Transfer::new(pid);
        let result = transaction(
            &transfer,
            "正文",
            &|| true,
            || transfer.target_read(),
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
    let transfer = Transfer::new(pid);
    let result = transaction(
        &transfer,
        "正文",
        &|| true,
        || transfer.target_read(),
        |guard| {
            assert!(guard());
            transfer.begin();
            assert_eq!(read().unwrap().value, "正文".as_bytes());
            c.set_selection_owner(window, reader.atoms.CLIPBOARD, 0u32)
                .unwrap()
                .check()
                .unwrap();
            Ok(())
        },
    );
    assert_eq!(result, Ok(()));
    assert_eq!(reader.owner()?, window);
    Ok(())
}

#[test]
fn temporary_body_requires_current_dispatch_reader_and_focus() {
    let transfer = Transfer::new(42);
    let done = AtomicBool::new(false);
    let focus = AtomicBool::new(true);
    let offer = Offer {
        text: "临时",
        transfer: &transfer,
        done: &done,
        valid: &|| focus.load(Ordering::Acquire),
    };
    assert_eq!(
        offer.reader(|| panic!("must not query XRes before dispatch")),
        None
    );
    transfer.begin();
    assert_eq!(offer.reader(|| None), None);
    assert_eq!(offer.reader(|| Some(99)), None);
    assert_eq!(offer.reader(|| Some(42)), Some(Reader::Target));
    focus.store(false, Ordering::Release);
    assert_eq!(offer.reader(|| Some(42)), None);
    done.store(true, Ordering::Release);
    focus.store(true, Ordering::Release);
    let next = Transfer::new(42);
    next.begin();
    assert_eq!(offer.reader(|| Some(42)), None);
    assert!(!next.target_read());
}

#[test]
fn dispatch_or_read_alone_never_authorizes_restore() {
    let transfer = Transfer::new(std::process::id());
    transfer.begin();
    assert_eq!(
        delivery(&transfer, Ok(()), || true, false),
        Err(Reason::Partial)
    );
    transfer.complete(Reader::Target);
    assert_eq!(
        delivery(&transfer, Ok(()), || false, false),
        Err(Reason::Partial)
    );
    assert_eq!(
        delivery(&transfer, Err(Reason::Partial), || true, false),
        Err(Reason::Partial)
    );
    assert_eq!(delivery(&transfer, Ok(()), || true, false), Ok(()));
}

#[cfg(test)]
pub(super) fn targets_without_consumption() -> Result<()> {
    let reader = Selection::snapshot()?;
    let transfer = Transfer::new(std::process::id());
    let result = transaction(
        &transfer,
        "仍在粘贴",
        &|| true,
        || transfer.target_read(),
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
    assert!(arboard::Clipboard::new()?.get_text().is_err());
    Ok(())
}

#[test]
fn portal_reader_identity_and_recovery() {
    let transfer = Transfer::new(3);
    let done = AtomicBool::new(false);
    let offer = Offer {
        transfer: &transfer,
        done: &done,
        text: "",
        valid: &|| true,
    };
    assert_eq!(offer.reader(|| Some(7)), None);
    assert!(may_restore(&transfer, Err(Reason::Changed)));
    transfer.begin();
    assert_eq!(offer.reader(|| None), None);
    assert_eq!(offer.reader(|| Some(99)), None);
    // Even the compositor cannot take the draft and combine its read
    // with a separately observed widget change.
    assert_eq!(offer.reader(|| Some(7)), None);
    assert!(!transfer.target_read());
    assert!(!may_restore(&transfer, Err(Reason::Changed)));
    transfer.complete(Reader::Target);
    assert_eq!(
        delivery(&transfer, Ok(()), || false, true),
        Err(Reason::Unverified)
    );
    assert!(!may_restore(&transfer, Err(Reason::Unverified)));
    assert_eq!(delivery(&transfer, Ok(()), || true, true), Ok(()));
    assert!(!may_restore(&transfer, Err(Reason::Partial)));
    done.store(true, Ordering::Release);
    assert_eq!(offer.reader(|| Some(7)), None);
}
