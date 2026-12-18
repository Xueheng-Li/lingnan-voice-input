use crate::desktop::{Desktop, Event, Events, Surface};
use anyhow::{Context, Result, bail, ensure};
use ashpd::desktop::global_shortcuts::{GlobalShortcuts, NewShortcut};
use futures_util::StreamExt;
use ksni::TrayMethods;
use lingnan_core::insertion::{Bound, Reason};
use x11rb::{
    connection::Connection,
    protocol::{Event as XEvent, xproto::*, xtest},
    rust_connection::RustConnection,
};

mod clipboard;
mod focus;
#[cfg(test)]
mod gtk;
mod seat;
pub(crate) use clipboard::write_wayland;
pub mod remote;
use lingnan_core::insertion::{Attempt, Target, check};

pub struct Native;
impl Desktop for Native {
    fn target(&self) -> Bound {
        let (generation, pid) = focus::snapshot()?;
        // Wayland has no global window handle. Bind to the grant generation
        // and observed focus epoch. Epoch zero supports copy only.
        let window = if wayland() {
            remote::epoch()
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
    fn deliver(&self, b: Bound, text: &str, valid: &dyn Fn() -> bool) -> Attempt {
        let mut dispatched = false;
        let result = (|| {
            let target = check(b, self.target())?;
            if target.window == 0 {
                return Err(Reason::Unsupported);
            }
            let current = || valid() && self.target() == b;
            let transfer = clipboard::Transfer::new(target.pid);
            let receipt = focus::arm(target.focus, text, transfer.clone())?;
            let result = clipboard::transaction(
                &transfer,
                text,
                &current,
                || receipt.confirmed(),
                |guard| {
                    if wayland() {
                        remote::paste(target.window, guard, || transfer.begin())
                    } else if guard() {
                        paste_guarded(target.window as u32, guard, || transfer.begin())
                            .map_err(|_| Reason::Partial)
                    } else {
                        Err(Reason::Changed)
                    }
                },
            );
            if result == Err(Reason::Partial) {
                focus::unconfirmed();
            }
            dispatched = result.is_ok() || result == Err(Reason::Partial);
            check(b, self.target())?;
            result.map(|()| target)
        })();
        Attempt { dispatched, result }
    }
    fn guarded(&self, b: Bound, text: Option<&str>, valid: &dyn Fn() -> bool) -> Bound {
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
async fn portal(tx: Events, key: char) -> Result<()> {
    let proxy = GlobalShortcuts::new().await?;
    let session = proxy.create_session().await?;
    let handle = serde_json::to_value(&session)?;
    let mut closed = session.receive_closed().await?;
    let mut down = proxy.receive_activated().await?;
    let mut up = proxy.receive_deactivated().await?;
    let trigger = format!("CTRL+SHIFT+{key}");
    let bindings =
        [NewShortcut::new("toggle", "开始或停止听写").preferred_trigger(trigger.as_str())];
    let response = proxy
        .bind_shortcuts(&session, &bindings, None)
        .await?
        .response()?;
    ensure!(
        response.shortcuts().iter().any(|s| s.id() == "toggle"),
        "未授权全局热键"
    );
    let _key = tx.attach(Surface::Hotkey);
    loop {
        tokio::select! {
            _ = closed.next() => bail!("全局热键会话已关闭"),
            _ = tx.closed() => return Ok(()),
            event = down.next() => {
                let event = event.context("热键不可用")?;
                if handle == event.session_handle().as_str() && event.shortcut_id() == "toggle" {
                    tx.emit(Event::Toggle)
                }
            },
            event = up.next() => { event.context("热键不可用")?; }
        }
    }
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
struct Tray(Events, String);
impl ksni::Tray for Tray {
    fn watcher_offline(&self, _: ksni::OfflineReason) -> bool {
        false
    }
    fn id(&self) -> String {
        "lingnan-voice-desktop".into()
    }
    fn title(&self) -> String {
        format!("Voice2Text · {}", self.1)
    }
    fn icon_name(&self) -> String {
        "audio-input-microphone".into()
    }
    fn activate(&mut self, _: i32, _: i32) {
        self.0.emit(Event::Toggle);
    }
    fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
        let status = ksni::menu::StandardItem {
            label: format!("状态：{}", self.1),
            enabled: false,
            ..Default::default()
        };
        let mut menu = vec![status.into()];
        if wayland() {
            let state = remote::status();
            menu.push(
                ksni::menu::StandardItem {
                    label: format!("Wayland 自动上屏：{} · {}", state.label(), state.action()),
                    enabled: self.0.active().is_none() && state != remote::Status::Requesting,
                    activate: Box::new(|_: &mut Self| remote::authorize()),
                    ..Default::default()
                }
                .into(),
            );
        }
        menu.extend(crate::desktop::MENU.iter().copied().map(|(label, event)| {
            ksni::menu::StandardItem {
                enabled: crate::desktop::available(event, self.0.active().is_some()),
                label: label.into(),
                activate: Box::new(move |s: &mut Self| {
                    s.0.emit(event);
                }),
                ..Default::default()
            }
            .into()
        }));
        menu
    }
}
pub fn controls(tx: Events, key: char, mut status: tokio::sync::watch::Receiver<String>) {
    let tray = tx.clone();
    tokio::spawn(async move {
        let mut auth = remote::subscribe();
        let initial = status.borrow_and_update().clone();
        match Tray(tray.clone(), initial).spawn().await {
            Ok(handle) => {
                let _tray = tray.attach(Surface::Tray);
                loop {
                    tokio::select! {
                        changed=auth.changed()=>if changed.is_err(){break},
                        changed=status.changed()=>if changed.is_err(){break},
                        _=tokio::time::sleep(std::time::Duration::from_millis(50))=>if handle.is_closed(){break}else{continue}
                    }
                    let latest = status.borrow_and_update().clone();
                    if handle.update(move |t| t.1 = latest).await.is_none() {
                        break;
                    }
                }
            }
            Err(_) => eprintln!("托盘不可用，请使用终端"),
        }
    });
    tokio::spawn(async move {
        let result = if wayland() {
            portal(tx, key).await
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
                            // A background client read the text first. Only the
                            // later target acknowledgement permits restoration.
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
