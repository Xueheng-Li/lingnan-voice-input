//! AT-SPI reports focus changes for participating clients only. Inspect the
//! role, never the accessible name, text, value or surrounding document.
use anyhow::{Context, Result};
use futures_util::StreamExt;
use lingnan_core::insertion::Reason;
use std::{sync::Mutex, time::Duration};
use zbus::{Connection, MatchRule, MessageStream, Proxy, connection::Builder, message::Type};

#[derive(Default)]
struct Focus {
    locked: bool,
    generation: usize,
    veto: Option<Reason>,
}
static CURRENT: Mutex<Focus> = Mutex::new(Focus {
    locked: false,
    generation: 0,
    veto: None,
});

pub(super) fn snapshot() -> Result<usize, Reason> {
    let f = CURRENT.lock().unwrap();
    if f.locked {
        return Err(Reason::Secure);
    }
    match f.veto {
        Some(reason) => Err(reason),
        None => Ok(f.generation),
    }
}
fn role_veto(role: u32) -> Option<Reason> {
    match role {
        40 => Some(Reason::Secure),      // ATSPI_ROLE_PASSWORD_TEXT
        60 => Some(Reason::Unsupported), // terminal, Ctrl+V may quote the next key
        _ => None,
    }
}
async fn watch() -> Result<()> {
    let bus = Connection::session().await?;
    let address: String = Proxy::new(&bus, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus")
        .await?
        .call("GetAddress", &())
        .await?;
    let c = Builder::address(address.as_str())?.build().await?;
    let m = MatchRule::builder()
        .msg_type(Type::Signal)
        .interface("org.a11y.atspi.Event.Object")?
        .member("StateChanged")?
        .arg(0, "focused")?
        .build();
    let mut events = MessageStream::for_match_rule(m, &c, Some(128)).await?;
    let registry = Proxy::new(
        &c,
        "org.a11y.atspi.Registry",
        "/org/a11y/atspi/registry",
        "org.a11y.atspi.Registry",
    )
    .await?;
    let _: () = registry
        .call(
            "RegisterEvent",
            &("object:state-changed:focused", Vec::<String>::new(), ""),
        )
        .await?;
    while let Some(event) = events.next().await {
        let event = event?;
        // Legacy and modern AT-SPI signals differ after the detail fields.
        let (_, focused): (String, i32) = event.body().deserialize_unchecked()?;
        {
            let mut f = CURRENT.lock().unwrap();
            f.generation += 1;
            if focused == 0 {
                continue;
            }
            f.veto = Some(Reason::Unknown);
        }
        let header = event.header();
        let lookup = async {
            let msg = c
                .call_method(
                    Some(header.sender().context("无来源")?.as_str()),
                    header.path().context("无路径")?,
                    Some("org.a11y.atspi.Accessible"),
                    "GetRole",
                    &(),
                )
                .await?;
            Ok::<u32, anyhow::Error>(msg.body().deserialize()?)
        };
        if let Ok(Ok(role)) = tokio::time::timeout(Duration::from_millis(100), lookup).await {
            CURRENT.lock().unwrap().veto = role_veto(role);
        }
    }
    Ok(())
}
async fn watch_screen_lock() -> Result<()> {
    let bus = Connection::session().await?;
    let saver = Proxy::new(
        &bus,
        "org.freedesktop.ScreenSaver",
        "/org/freedesktop/ScreenSaver",
        "org.freedesktop.ScreenSaver",
    )
    .await?;
    let mut events = saver.receive_signal("ActiveChanged").await?;
    let set = |locked| {
        let mut focus = CURRENT.lock().unwrap();
        if focus.locked != locked {
            focus.generation += 1;
            focus.locked = locked;
        }
    };
    set(saver.call("GetActive", &()).await?);
    while let Some(event) = events.next().await {
        set(event.body().deserialize()?);
    }
    Ok(())
}
pub(super) fn start() {
    tokio::spawn(async {
        let _ = watch_screen_lock().await;
    });
    tokio::spawn(async {
        let _ = watch().await;
        eprintln!("AT-SPI 焦点监听不可用，无法检测未报告的密码框");
    });
}

#[test]
fn password_and_terminal_roles_block_paste() {
    assert_eq!(role_veto(40), Some(Reason::Secure));
    assert_eq!(role_veto(60), Some(Reason::Unsupported));
    assert_eq!(role_veto(79), None);
}
