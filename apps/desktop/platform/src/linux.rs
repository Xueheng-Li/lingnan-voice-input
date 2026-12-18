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

pub struct Native;
impl Desktop for Native {
    // Neither X focus nor the Portal proves password / IME state or read receipt.
    fn target(&self) -> Bound {
        Err(Reason::Unknown)
    }
    fn insert(&self, _: Bound, _: &str) -> Bound {
        self.target()
    }
    fn enter(&self, _: Bound) -> Bound {
        self.target()
    }
}
fn wayland() -> bool {
    std::env::var_os("WAYLAND_DISPLAY").is_some()
        || std::env::var("XDG_SESSION_TYPE").is_ok_and(|s| s == "wayland")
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
                escape.take();
                for mask in grabbed.drain(..) {
                    c.ungrab_key(esc, root, mask)?.check()?
                }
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
    ensure!(!wayland(), "Wayland 禁止注入");
    let (c, _) = x11rb::connect(None)?;
    let ctrl = code(&c, 0xffe3)?;
    let v = code(&c, b'v' as u32)?;
    ensure!(
        focus > 1 && c.get_input_focus()?.reply()?.focus == focus,
        "焦点已改变"
    );
    for (kind, key) in [
        (KEY_PRESS_EVENT, ctrl),
        (KEY_PRESS_EVENT, v),
        (KEY_RELEASE_EVENT, v),
        (KEY_RELEASE_EVENT, ctrl),
    ] {
        xtest::fake_input(&c, kind, key, 0, 0, 0, 0, 0)?.check()?
    }
    Ok(())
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
        menu.extend(
            [
                ("开始 / 停止听写", Event::Toggle),
                ("本次请求 AI 润色（未配置时用原文）", Event::Polish),
                ("取消", Event::Cancel),
                ("复制最近未插入的文字", Event::Copy),
                ("退出 Voice2Text", Event::Quit),
            ]
            .into_iter()
            .map(|(label, event)| {
                ksni::menu::StandardItem {
                    enabled: !matches!(event, Event::Polish) || self.0.active().is_none(),
                    label: label.into(),
                    activate: Box::new(move |s: &mut Self| {
                        s.0.emit(event);
                    }),
                    ..Default::default()
                }
                .into()
            }),
        );
        menu
    }
}
pub fn controls(tx: Events, key: char, mut status: tokio::sync::watch::Receiver<String>) {
    let tray = tx.clone();
    tokio::spawn(async move {
        let initial = status.borrow_and_update().clone();
        match Tray(tray.clone(), initial).spawn().await {
            Ok(handle) => {
                let _tray = tray.attach(Surface::Tray);
                loop {
                    tokio::select! {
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
    let (c, screen) = x11rb::connect(Some(&display))?;
    let root = c.setup().roots[screen].root;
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
