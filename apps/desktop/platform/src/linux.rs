use crate::desktop::{Desktop, Event, Events, Surface};
use anyhow::{Context, Result, bail, ensure};
use ksni::TrayMethods;
use lingnan_core::insertion::{Bound, Reason};
use x11rb::{
    connection::Connection,
    protocol::{Event as XEvent, xproto::*, xtest},
    rust_connection::RustConnection,
};

pub mod accessibility;
mod clipboard;
mod focus;
#[cfg(test)]
mod gtk;
mod portal;
mod seat;
pub(crate) use clipboard::{copy_explicit, write_wayland};
pub mod remote;
use lingnan_core::insertion::{Attempt, Target, check};

/// Keep the spawning thread alive until the child is reaped. Linux delivers
/// the death signal when that thread exits, including on a client crash.
pub fn kill_on_parent_exit(command: &mut std::process::Command) {
    use rustix::process::{Signal, getpid, getppid, set_parent_process_death_signal};
    use std::os::unix::process::CommandExt;
    let parent = getpid();
    // SAFETY: between fork and exec only issue direct syscalls, with no locks
    // or allocations. Check for parent death in the gap before prctl.
    unsafe {
        command.pre_exec(move || {
            set_parent_process_death_signal(Some(Signal::KILL))?;
            if getppid() != Some(parent) {
                return Err(std::io::ErrorKind::Interrupted.into());
            }
            Ok(())
        });
    }
}

/// Request orderly shutdown only while this child is still unreaped.
pub fn terminate_child(child: &mut std::process::Child) -> std::io::Result<()> {
    use rustix::process::{Pid, Signal, kill_process};
    if child.try_wait()?.is_none() {
        kill_process(Pid::from_child(child), Signal::TERM)?;
    }
    Ok(())
}

pub struct Native;
impl Desktop for Native {
    fn delivery_timeout(&self) -> std::time::Duration {
        // Include portal IPC, rich clipboard snapshot and restoration.
        std::time::Duration::from_secs(if wayland() { 4 } else { 2 })
    }
    fn target(&self) -> Bound {
        if wayland()
            && let window @ 1.. = remote::epoch()
        {
            let (focus, pid) = focus::portal_snapshot()?;
            return Ok(Target { pid, window, focus });
        }
        let (generation, pid) = focus::snapshot()?;
        // Wayland has no global window handle. Bind to the grant generation
        // and observed focus epoch. Epoch zero supports copy only.
        let window = if wayland() {
            0
        } else {
            let (c, _) = x11rb::connect(None).map_err(|_| Reason::Unknown)?;
            let xid = c
                .get_input_focus()
                .map_err(|_| Reason::Unknown)?
                .reply()
                .map_err(|_| Reason::Unknown)?
                .focus;
            if xid <= 1 || x11_pid(&c, xid) != Some(pid) {
                return Err(Reason::Unknown);
            }
            xid as usize
        };
        Ok(Target {
            pid,
            window,
            focus: generation,
        })
    }
    fn insert(&self, b: Bound, text: &str) -> Bound {
        self.deliver(b, text, &|| true).result
    }
    fn deliver(&self, b: Bound, text: &str, valid: &(dyn Fn() -> bool + Sync)) -> Attempt {
        let mut dispatched = false;
        let result = (|| {
            let target = check(b, self.target())?;
            if target.window == 0 {
                return Err(Reason::Unsupported);
            }
            let current = || valid() && self.target() == b && valid();
            let transfer = clipboard::Transfer::new(target.pid);
            let receipt = focus::arm(target.focus, text, transfer.clone())?;
            let result = clipboard::transaction(
                &transfer,
                text,
                &current,
                || receipt.confirmed(),
                |guard| {
                    if wayland() {
                        remote::paste(target.window, focus::terminal(target.focus), guard, || {
                            transfer.begin()
                        })
                    } else if guard() {
                        paste_guarded(target.window as u32, guard, || transfer.begin())
                            .map_err(|_| Reason::Partial)
                    } else {
                        Err(Reason::Changed)
                    }
                },
            );
            dispatched = transfer.started();
            check(b, self.target())?;
            result.map(|()| target)
        })();
        if wayland() {
            eprintln!(
                "[Wayland] portal_paste dispatched={dispatched} result={:?}",
                result.map(|_| ())
            );
        }
        Attempt { dispatched, result }
    }
    fn guarded(&self, b: Bound, text: Option<&str>, valid: &(dyn Fn() -> bool + Sync)) -> Bound {
        match text {
            Some(t) => self.deliver(b, t, valid).result,
            None => self.enter(b),
        }
    }
    fn enter(&self, _: Bound) -> Bound {
        Err(Reason::Unsupported)
    }
}
fn x11_pid(c: &RustConnection, mut window: Window) -> Option<u32> {
    let atom = c.intern_atom(true, b"_NET_WM_PID").ok()?.reply().ok()?.atom;
    for _ in 0..16 {
        let prop = c
            .get_property(false, window, atom, AtomEnum::CARDINAL, 0, 1)
            .ok()?
            .reply()
            .ok()?;
        if let Some(pid) = prop.value32().and_then(|mut words| words.next()) {
            return Some(pid);
        }
        let parent = c.query_tree(window).ok()?.reply().ok()?;
        if parent.parent == parent.root {
            return None;
        }
        window = parent.parent;
    }
    None
}
fn session_is_wayland(session: Option<&str>, display: bool) -> bool {
    match session {
        Some("x11") => false,
        Some("wayland") => true,
        _ => display,
    }
}
pub fn wayland() -> bool {
    session_is_wayland(
        std::env::var("XDG_SESSION_TYPE").ok().as_deref(),
        std::env::var_os("WAYLAND_DISPLAY").is_some_and(|s| !s.is_empty()),
    )
}
fn code(c: &RustConnection, sym: u32) -> Result<u8> {
    let first = c.setup().min_keycode;
    let map = c
        .get_keyboard_mapping(first, c.setup().max_keycode - first + 1)?
        .reply()?;
    let i = map
        .keysyms
        .chunks(map.keysyms_per_keycode as usize)
        .position(|s| s.contains(&sym))
        .context("找不到按键")?;
    Ok(first + i as u8)
}
fn lock_masks(c: &RustConnection) -> Result<Vec<ModMask>> {
    let map = c.get_modifier_mapping()?.reply()?;
    let num = code(c, 0xff7f).ok();
    let mut masks = vec![ModMask::default(), ModMask::LOCK];
    let width = map.keycodes_per_modifier() as usize;
    if let Some(num) = num
        && width > 0
        && let Some(slot) = map
            .keycodes
            .chunks_exact(width)
            .position(|keys| keys.contains(&num))
        && slot >= 3
    {
        let bit = ModMask::from(1u16 << slot);
        masks.extend([bit, bit | ModMask::LOCK]);
    }
    Ok(masks)
}
fn x11(tx: Events, key: char, display: Option<&str>) -> Result<()> {
    let (c, screen) = x11rb::connect(display)?;
    let root = c.setup().roots[screen].root;
    let key = code(&c, key.to_ascii_lowercase() as u32)?;
    let masks = lock_masks(&c)?;
    for &mask in &masks {
        c.grab_key(
            false,
            root,
            ModMask::CONTROL | ModMask::SHIFT | mask,
            key,
            GrabMode::ASYNC,
            GrabMode::ASYNC,
        )?
        .check()?
    }
    let _key = tx.attach(Surface::Hotkey);
    let mut escape = None;
    let mut grabbed = Vec::new();
    let mut last = None;
    let esc = code(&c, 0xff1b)?;
    let mut listening = false;
    while !tx.is_closed() {
        if tx.active().is_some() != listening {
            listening = !listening;
            if listening {
                for &mask in &masks {
                    if c.grab_key(false, root, mask, esc, GrabMode::ASYNC, GrabMode::ASYNC)?
                        .check()
                        .is_ok()
                    {
                        grabbed.push(mask)
                    }
                }
                if grabbed.len() == masks.len() {
                    escape = Some(tx.attach(Surface::Escape))
                } else {
                    eprintln!("部分锁定键状态下 Esc 冲突，请通过托盘或终端取消")
                }
            } else {
                for mask in grabbed.drain(..) {
                    c.ungrab_key(esc, root, mask)?.check()?
                }
                escape.take();
            }
        }
        match c.poll_for_event()? {
            Some(XEvent::KeyPress(e)) if e.detail == esc && listening => tx.emit(Event::Cancel),
            Some(XEvent::KeyPress(e)) if e.detail == key && last != Some(e.time) => {
                tx.emit(Event::Toggle)
            }
            Some(XEvent::KeyRelease(e)) if e.detail == key => last = Some(e.time),
            None => std::thread::sleep(std::time::Duration::from_millis(20)),
            _ => (),
        }
    }
    Ok(())
}
/// Low-level adapter for a verified X11 paste transaction. Never used under XWayland.
pub fn simulate_paste(focus: u32) -> Result<()> {
    paste_guarded(focus, &|| true, || {})
}
fn paste_guarded(focus: u32, valid: &dyn Fn() -> bool, begin: impl FnOnce()) -> Result<()> {
    ensure!(!wayland(), "Wayland 禁止注入");
    let (c, _) = x11rb::connect(None)?;
    let ctrl = code(&c, 0xffe3)?;
    let v = code(&c, b'v' as u32)?;
    ensure!(
        focus > 1 && c.get_input_focus()?.reply()?.focus == focus,
        "焦点已改变"
    );
    let emit = |kind, key| -> Result<()> {
        xtest::fake_input(&c, kind, key, 0, 0, 0, 0, 0)?.check()?;
        Ok(())
    };
    ensure!(valid(), "已取消");
    emit(KEY_PRESS_EVENT, ctrl)?;
    let result = (|| {
        ensure!(valid(), "已取消");
        begin();
        let down = emit(KEY_PRESS_EVENT, v);
        let up = emit(KEY_RELEASE_EVENT, v);
        down.and(up)
    })();
    let released = emit(KEY_RELEASE_EVENT, ctrl);
    result.and(released)
}
use crate::tray::{self, Row};
struct Tray(Events, String, (Option<String>, bool), tray::State);

fn item(row: Row) -> ksni::MenuItem<Tray> {
    use ksni::menu::{CheckmarkItem, StandardItem, SubMenu};
    let escape = |s: String| s.replace('_', "__");
    match row {
        Row::Separator => ksni::MenuItem::Separator,
        Row::Info(label) => StandardItem {
            label: escape(label),
            enabled: false,
            ..Default::default()
        }
        .into(),
        Row::Sub(label, children) => SubMenu {
            label: escape(label),
            submenu: children.into_iter().map(item).collect(),
            ..Default::default()
        }
        .into(),
        Row::Action {
            label,
            checked,
            enabled,
            event,
        } => {
            let activate = Box::new(move |s: &mut Tray| s.0.emit(event));
            // D-Bus menu hosts may optimistically toggle a CheckmarkItem.
            // A read-only status belongs to the editor command's label.
            if matches!(event, Event::Settings(true)) {
                StandardItem {
                    label: if checked == Some(true) {
                        format!("✓ {label}")
                    } else {
                        label
                    },
                    enabled,
                    activate,
                    ..Default::default()
                }
                .into()
            } else if let Some(checked) = checked {
                CheckmarkItem {
                    label: escape(label),
                    checked,
                    enabled,
                    activate,
                    ..Default::default()
                }
                .into()
            } else {
                StandardItem {
                    label: escape(label),
                    enabled,
                    activate,
                    ..Default::default()
                }
                .into()
            }
        }
    }
}
#[test]
fn hotword_status_is_a_command_even_on_repeated_activation() {
    let (events, mut rx, _) = crate::desktop::channel();
    let mut tray = Tray(events, String::new(), (None, false), tray::State::default());
    tray.3.gui = true;
    for enabled in [false, true] {
        tray.3.refresh(&lingnan_core::config::Config {
            hotword_enabled: enabled,
            ..Default::default()
        });
        let row = tray
            .3
            .menu("", None, false, false)
            .into_iter()
            .find(|r| {
                matches!(
                    r,
                    Row::Action {
                        event: Event::Settings(true),
                        ..
                    }
                )
            })
            .unwrap();
        let ksni::MenuItem::Standard(command) = item(row) else {
            panic!("toggleable editor")
        };
        assert_eq!(
            command.label,
            if enabled {
                "✓ 编辑 ASR 热词库…"
            } else {
                "编辑 ASR 热词库…"
            }
        );
        for _ in 0..2 {
            (command.activate)(&mut tray);
            assert!(matches!(rx.try_recv(), Ok(Event::Settings(true))));
            assert!(rx.try_recv().is_err());
        }
    }
}

impl ksni::Tray for Tray {
    fn watcher_offline(&self, _: ksni::OfflineReason) -> bool {
        false
    }
    fn id(&self) -> String {
        "lingnan-voice-desktop".into()
    }
    fn title(&self) -> String {
        tray::NAME.into()
    }
    fn tool_tip(&self) -> ksni::ToolTip {
        ksni::ToolTip {
            title: tray::NAME.into(),
            ..Default::default()
        }
    }
    fn icon_pixmap(&self) -> Vec<ksni::Icon> {
        self.3
            .icon
            .frames()
            .map(|(n, dib)| {
                let mut data = tray::icon::Icon::rgba(n, dib);
                for pixel in data.as_chunks_mut::<4>().0 {
                    pixel.rotate_right(1);
                }
                ksni::Icon {
                    width: n as i32,
                    height: n as i32,
                    data,
                }
            })
            .collect()
    }
    fn activate(&mut self, _: i32, _: i32) {
        self.0.emit(Event::Toggle);
    }
    fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
        let rows = self.3.menu(
            &self.1,
            self.2.0.as_deref(),
            self.0.active().is_some(),
            self.2.1,
        );
        let settings = rows
            .iter()
            .position(|r| {
                matches!(
                    r,
                    Row::Action {
                        event: Event::Settings(false),
                        ..
                    }
                )
            })
            .unwrap();
        let mut menu: Vec<_> = rows.into_iter().map(item).collect();
        if wayland() {
            let state = remote::status();
            let access = accessibility::status();
            let hint = if access.can_enable() {
                "请在「ASR 服务地址设置…」中启用辅助功能"
            } else if access != accessibility::Status::Enabled {
                access.label()
            } else if accessibility::writable() {
                "已检测到可写控件"
            } else {
                "请聚焦文本框，必要时重启编辑器"
            };
            menu.insert(
                settings + 1,
                item(Row::Info(format!(
                    "Wayland 自动上屏：{} · {hint}",
                    state.label()
                ))),
            );
            menu.insert(
                settings + 2,
                ksni::menu::StandardItem {
                    label: state.action().into(),
                    enabled: self.0.active().is_none() && state != remote::Status::Requesting,
                    activate: Box::new(|_: &mut Self| remote::authorize()),
                    ..Default::default()
                }
                .into(),
            );
        }
        menu
    }
}
pub fn controls(
    tx: Events,
    key: char,
    mut status: tokio::sync::watch::Receiver<String>,
    mut state: tray::Updates,
) {
    let tray = tx.clone();
    tokio::spawn(async move {
        let mut auth = remote::subscribe();
        let mut access = accessibility::subscribe();
        let mut widget = accessibility::WRITABLE.subscribe();
        let initial = status.borrow_and_update().clone();
        let snapshot = state.borrow_and_update().clone();
        let mut keys = tray.keys(key, wayland());
        match Tray(tray.clone(), initial, keys.clone(), snapshot)
            .spawn()
            .await
        {
            Ok(handle) => {
                let _tray = tray.attach(Surface::Tray);
                loop {
                    tokio::select! {
                        changed=state.changed()=>if changed.is_err(){break},
                        changed=access.changed()=>if changed.is_err(){break},
                        changed=widget.changed()=>if changed.is_err(){break},
                        changed=auth.changed()=>if changed.is_err(){break},
                        changed=status.changed()=>if changed.is_err(){break},
                        _=tokio::time::sleep(std::time::Duration::from_millis(50))=>if handle.is_closed(){break}else if keys==tray.keys(key,wayland()){continue}
                    }
                    keys = tray.keys(key, wayland());
                    let updated = keys.clone();
                    let latest = status.borrow_and_update().clone();
                    let snapshot = state.borrow_and_update().clone();
                    if handle
                        .update(move |t| {
                            t.1 = latest;
                            t.2 = updated;
                            t.3 = snapshot;
                        })
                        .await
                        .is_none()
                    {
                        break;
                    }
                }
            }
            Err(_) => eprintln!("托盘不可用，请使用控制窗口或终端"),
        }
    });
    tokio::spawn(async move {
        let result = if wayland() {
            portal::shortcuts(tx, key).await
        } else {
            tokio::task::spawn_blocking(move || x11(tx, key, None)).await?
        };
        if let Err(e) = result {
            eprintln!("热键受限，请使用托盘或终端 {e}")
        }
        Ok::<_, anyhow::Error>(())
    });
}

#[test]
#[ignore = "requires Xvfb on PATH, creates a new isolated X server"]
fn escape_under_caps_and_num_lock() -> Result<()> {
    use std::{
        io::{BufRead, BufReader},
        process::{Child, Command, Stdio},
        time::{Duration, Instant},
    };
    struct Server(Child);
    impl Drop for Server {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let mut server = Server(
        Command::new("Xvfb")
            .args([
                "-noreset",
                "-displayfd",
                "1",
                "-nolisten",
                "tcp",
                "-screen",
                "0",
                "640x480x24",
            ])
            .stdout(Stdio::piped())
            .spawn()?,
    );
    let mut line = String::new();
    BufReader::new(server.0.stdout.take().unwrap()).read_line(&mut line)?;
    let display = format!(":{}", line.trim().parse::<u16>()?);
    let dir = tempfile::tempdir()?;
    let status = Command::new(std::env::current_exe()?)
        .args([
            "--exact",
            "linux::explicit_copy_on_isolated_display",
            "--ignored",
        ])
        .env("DISPLAY", &display)
        .env("VOICE2TEXT_XVFB", &display)
        .env("XDG_SESSION_TYPE", "wayland")
        .env("XDG_RUNTIME_DIR", dir.path())
        .env("WAYLAND_DISPLAY", "nonexistent-wayland-socket")
        .env_remove("WAYLAND_SOCKET")
        .env_remove("XDG_CURRENT_DESKTOP")
        .status()?;
    ensure!(status.success(), "Wayland 显式复制回退失败");
    let status = Command::new(std::env::current_exe()?)
        .args([
            "--exact",
            "linux::paste_on_isolated_display",
            "--ignored",
            "--nocapture",
        ])
        .env("DISPLAY", &display)
        .env("XDG_SESSION_TYPE", "x11")
        .env_remove("WAYLAND_DISPLAY")
        .env("VOICE2TEXT_XVFB", &display)
        .status()?;
    ensure!(status.success(), "X11 粘贴回归失败");
    let (c, screen) = x11rb::connect(Some(&display))?;
    let root = c.setup().roots[screen].root;
    // The child deliberately leaves focus at None. With -noreset, restore
    // the root explicitly before exercising passive key grabs.
    c.set_input_focus(InputFocus::POINTER_ROOT, root, 0u32)?
        .check()?;
    let masks = lock_masks(&c)?;
    assert_eq!(masks.len(), 4);
    let (tx, rx, f) = crate::desktop::channel();
    let listener = std::thread::spawn(move || x11(tx, 'R', Some(&display)));
    let wait = |predicate: &dyn Fn() -> bool| {
        let start = Instant::now();
        while !predicate() {
            assert!(start.elapsed() < Duration::from_secs(2));
            std::thread::sleep(Duration::from_millis(5))
        }
    };
    wait(&|| f.capabilities().stop);
    assert!(!f.capabilities().ready());
    let key = |sym, pressed| -> Result<()> {
        xtest::fake_input(
            &c,
            if pressed {
                KEY_PRESS_EVENT
            } else {
                KEY_RELEASE_EVENT
            },
            code(&c, sym)?,
            0,
            0,
            0,
            0,
            0,
        )?
        .check()?;
        Ok(())
    };
    for toggle in [0, 0xffe5, 0xff7f, 0xffe5] {
        if toggle != 0 {
            key(toggle, true)?;
            key(toggle, false)?;
        }
        for sym in [0xffe3, 0xffe1, 0x72] {
            key(sym, true)?
        }
        for sym in [0x72, 0xffe1, 0xffe3] {
            key(sym, false)?
        }
        wait(&|| f.capabilities().cancel);
        let id = f.active().unwrap();
        key(0xff1b, true)?;
        key(0xff1b, false)?;
        wait(&|| !f.valid(id));
        assert!(!f.commit(id));
        wait(&|| !f.capabilities().cancel);
        // A second client must be able to grab every Esc variant again.
        let esc = code(&c, 0xff1b)?;
        for &mask in &masks {
            c.grab_key(false, root, mask, esc, GrabMode::ASYNC, GrabMode::ASYNC)?
                .check()?;
            c.ungrab_key(esc, root, mask)?.check()?;
        }
    }
    drop(rx);
    listener.join().unwrap()
}

pub fn init_settings() {
    if wayland() {
        remote::init(false);
        focus::start();
    }
}

pub fn init_insertion() {
    focus::start();
    remote::init(true);
}

#[test]
fn native_session_wins_over_stale_environment() {
    assert!(session_is_wayland(Some("wayland"), false));
    assert!(!session_is_wayland(Some("x11"), true));
    assert!(session_is_wayland(None, true));
    assert!(!session_is_wayland(None, false));
}

#[test]
#[ignore = "child process of escape_under_caps_and_num_lock"]
fn explicit_copy_on_isolated_display() -> Result<()> {
    let Ok(display) = std::env::var("VOICE2TEXT_XVFB") else {
        return Ok(());
    };
    assert_eq!(display, std::env::var("DISPLAY")?);
    assert!(wayland());
    let mut clipboard = crate::desktop::Clipboard::default();
    clipboard.write_explicit("手动复制")?;
    assert_eq!(arboard::Clipboard::new()?.get_text()?, "手动复制");
    Ok(())
}

#[test]
#[ignore = "child process of escape_under_caps_and_num_lock"]
fn paste_on_isolated_display() -> Result<()> {
    use std::time::{Duration, Instant};
    let Ok(display) = std::env::var("VOICE2TEXT_XVFB") else {
        return Ok(());
    };
    assert_eq!(display, std::env::var("DISPLAY")?);
    let (c, screen) = x11rb::connect(None)?;
    let w = c.generate_id()?;
    c.create_window(
        0,
        w,
        c.setup().roots[screen].root,
        0,
        0,
        100,
        100,
        0,
        WindowClass::INPUT_OUTPUT,
        0,
        &CreateWindowAux::new().event_mask(EventMask::KEY_PRESS | EventMask::KEY_RELEASE),
    )?
    .check()?;
    c.map_window(w)?.check()?;
    c.set_input_focus(InputFocus::PARENT, w, 0u32)?.check()?;
    assert_eq!(clipboard::focused_client(std::process::id()), Some(w));
    assert_eq!(clipboard::focused_client(u32::MAX), None);
    let bound = Native.target();
    // Raw X11 input focus without AT-SPI evidence cannot authorize a paste.
    assert_eq!(bound, Err(Reason::Unknown));
    let mut clipboard = arboard::Clipboard::new()?;
    clipboard.set_html("<b>原文</b>", Some("原文"))?;
    assert!(Native.deliver(bound, "取消", &|| false).result.is_err());
    let ctrl = code(&c, 0xffe3)?;
    let v = code(&c, 0x76)?;
    for concurrent in [false, true] {
        let (ack, rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            let transfer = clipboard::Transfer::new(std::process::id());
            clipboard::transaction(
                &transfer,
                "新文字",
                &|| true,
                || rx.recv_timeout(Duration::from_secs(2)).is_ok(),
                |guard| paste_guarded(w, guard, || transfer.begin()).map_err(|_| Reason::Partial),
            )
        });
        let until = Instant::now() + Duration::from_secs(2);
        let mut keys = vec![];
        while keys.len() < 4 && Instant::now() < until {
            match c.poll_for_event()? {
                Some(XEvent::KeyPress(event)) => {
                    keys.push((event.detail, true));
                    if event.detail == v {
                        assert_eq!(clipboard.get_text()?, "新文字");
                        if concurrent {
                            clipboard.set_text("用户复制")?;
                        } else {
                            // A read by the bound process still needs acknowledgement.
                            std::thread::sleep(Duration::from_millis(500));
                            assert_eq!(clipboard.get_text()?, "新文字");
                        }
                        ack.send(())?;
                    }
                }
                Some(XEvent::KeyRelease(event)) => keys.push((event.detail, false)),
                _ => std::thread::sleep(Duration::from_millis(3)),
            }
        }
        assert_eq!(worker.join().unwrap(), Ok(()));
        assert_eq!(keys, [(ctrl, true), (v, true), (v, false), (ctrl, false)]);
        assert_eq!(
            clipboard.get_text()?,
            if concurrent { "用户复制" } else { "原文" }
        );
        if !concurrent {
            assert_eq!(clipboard.get().html()?, "<b>原文</b>");
        }
    }
    c.set_input_focus(InputFocus::NONE, 0u32, 0u32)?.check()?;
    assert!(simulate_paste(w).is_err());
    assert_eq!(clipboard.get_text()?, "用户复制");
    clipboard::targets_without_consumption()
}
