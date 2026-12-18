use crate::desktop::{Desktop, Event, Events};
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
fn x11(tx: Events, key: char) -> Result<()> {
    let (c, screen) = x11rb::connect(None)?;
    let root = c.setup().roots[screen].root;
    let key = code(&c, key.to_ascii_lowercase() as u32)?;
    for mask in [
        ModMask::default(),
        ModMask::LOCK,
        ModMask::M2,
        ModMask::M2 | ModMask::LOCK,
    ] {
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
    let mut last = None;
    let esc = code(&c, 0xff1b)?;
    let mut listening = false;
    while !tx.is_closed() {
        if tx.active().is_some() != listening {
            listening = !listening;
            if listening {
                if c.grab_key(
                    false,
                    root,
                    ModMask::default(),
                    esc,
                    GrabMode::ASYNC,
                    GrabMode::ASYNC,
                )?
                .check()
                .is_err()
                {
                    eprintln!("Esc 冲突，请通过托盘取消");
                }
            } else {
                c.ungrab_key(esc, root, ModMask::default())?.check()?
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
            Ok(handle) => loop {
                tokio::select! {
                    changed=status.changed()=>if changed.is_err(){break},
                    _=tokio::time::sleep(std::time::Duration::from_secs(1))=>if handle.is_closed(){break}else{continue}
                }
                let latest = status.borrow_and_update().clone();
                if handle.update(move |t| t.1 = latest).await.is_none() {
                    break;
                }
            },
            Err(_) => eprintln!("托盘不可用，请使用终端"),
        }
    });
    tokio::spawn(async move {
        let result = if wayland() {
            portal(tx, key).await
        } else {
            tokio::task::spawn_blocking(move || x11(tx, key)).await?
        };
        if let Err(e) = result {
            eprintln!("热键受限，请使用托盘或终端 {e}")
        }
        Ok::<_, anyhow::Error>(())
    });
}
