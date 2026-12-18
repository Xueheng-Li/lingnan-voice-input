//! Exercise the wire protocol on a private session bus, never the user's bus.
use super::*;
use std::{
    process::Command,
    sync::{Arc, Mutex},
    time::Duration,
};
use zbus::{
    Connection,
    message::Header,
    zvariant::{OwnedObjectPath, OwnedValue, Value},
};
pub(in crate::linux) type Dict = HashMap<String, OwnedValue>;

pub(in crate::linux) fn handle(h: &Header<'_>, o: &Dict, kind: &str, key: &str) -> OwnedObjectPath {
    let client = h
        .sender()
        .unwrap()
        .as_str()
        .trim_start_matches(':')
        .replace('.', "_");
    let token = <&str>::try_from(&o[key]).unwrap();
    format!("{BASE}/{kind}/{client}/{token}")
        .try_into()
        .unwrap()
}
pub(in crate::linux) async fn respond(
    c: &Connection,
    h: Header<'_>,
    o: Dict,
    result: Dict,
    status: u32,
) -> OwnedObjectPath {
    let path = handle(&h, &o, "request", "handle_token");
    c.emit_signal(
        h.sender().map(|s| s.as_str()),
        &path,
        "org.freedesktop.portal.Request",
        "Response",
        &(status, result),
    )
    .await
    .unwrap();
    path
}

#[derive(Clone, Default)]
pub(in crate::linux) struct Registry(Arc<Mutex<Vec<String>>>);

#[zbus::interface(name = "org.freedesktop.host.portal.Registry")]
impl Registry {
    fn register(&self, id: String, options: Dict, #[zbus(header)] h: Header<'_>) {
        assert_eq!(id, "lingnan-voice-input");
        assert!(options.is_empty());
        self.0.lock().unwrap().push(h.sender().unwrap().to_string());
    }
}

impl Registry {
    pub(in crate::linux) fn check(&self, h: &Header<'_>) {
        assert_eq!(*self.0.lock().unwrap(), [h.sender().unwrap().as_str()]);
    }
}

pub(in crate::linux) struct Shortcuts {
    pub(in crate::linux) registry: Option<Registry>,
    pub(in crate::linux) saved: bool,
}

fn bindings(bound: bool) -> Dict {
    let mut shortcuts = Vec::new();
    if bound {
        shortcuts.push((
            "toggle",
            HashMap::from([
                ("description", Value::from("开始或停止听写")),
                ("trigger_description", Value::from("Ctrl+Shift+K")),
            ]),
        ));
    }
    Dict::from([(
        "shortcuts".into(),
        OwnedValue::try_from(Value::from(shortcuts)).unwrap(),
    )])
}

#[zbus::interface(name = "org.freedesktop.portal.GlobalShortcuts")]
impl Shortcuts {
    #[zbus(property, name = "version")]
    fn version(&self) -> u32 {
        1
    }

    async fn create_session(
        &self,
        o: Dict,
        #[zbus(header)] h: Header<'_>,
        #[zbus(connection)] c: &Connection,
    ) -> OwnedObjectPath {
        assert_eq!(
            h.destination().unwrap().as_str(),
            c.unique_name().unwrap().as_str()
        );
        if let Some(registry) = &self.registry {
            registry.check(&h);
        }
        let session = handle(&h, &o, "session", "session_handle_token");
        assert_eq!(
            session.ends_with("/lingnan_voice_input"),
            self.registry.is_none()
        );
        if matches!(case().as_str(), "lost-create" | "closed-create") {
            return interrupt(c, &h, &o, &session).await;
        }
        let result = Dict::from([(
            "session_handle".into(),
            OwnedValue::try_from(Value::from(session.as_str())).unwrap(),
        )]);
        respond(c, h, o, result, 0).await
    }

    async fn list_shortcuts(
        &self,
        session: OwnedObjectPath,
        o: Dict,
        #[zbus(header)] h: Header<'_>,
        #[zbus(connection)] c: &Connection,
    ) -> OwnedObjectPath {
        if matches!(case().as_str(), "lost-list" | "closed-list") {
            return interrupt(c, &h, &o, &session).await;
        }
        if self.saved {
            activate(c, session).await;
        }
        respond(c, h, o, bindings(self.saved), 0).await
    }

    async fn bind_shortcuts(
        &self,
        session: OwnedObjectPath,
        shortcuts: Vec<(String, Dict)>,
        _parent: String,
        o: Dict,
        #[zbus(header)] h: Header<'_>,
        #[zbus(connection)] c: &Connection,
    ) -> OwnedObjectPath {
        if case() == "closed-bind" {
            return interrupt(c, &h, &o, &session).await;
        }
        assert!(!self.saved);
        assert_eq!(shortcuts.len(), 1);
        assert_eq!(shortcuts[0].0, "toggle");
        assert_eq!(
            <&str>::try_from(&shortcuts[0].1["preferred_trigger"]).unwrap(),
            "CTRL+SHIFT+R"
        );
        activate(c, session).await;
        respond(c, h, o, bindings(true), 0).await
    }
}

fn case() -> String {
    std::env::var("VOICE2TEXT_SHORTCUT_TEST_BUS").unwrap_or_default()
}

// Return a request path, then interrupt the session instead of replying.
async fn interrupt(
    c: &Connection,
    h: &Header<'_>,
    o: &Dict,
    session: &OwnedObjectPath,
) -> OwnedObjectPath {
    let bus = c.clone();
    let path = session.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(30)).await;
        if case().starts_with("lost-") {
            bus.release_name(NAME).await.unwrap();
        } else {
            bus.emit_signal(
                None::<&str>,
                &path,
                "org.freedesktop.portal.Session",
                "Closed",
                &Dict::new(),
            )
            .await
            .unwrap();
        }
    });
    handle(h, o, "request", "handle_token")
}

struct Replace(Connection);
#[zbus::interface(name = "org.freedesktop.host.portal.Registry")]
impl Replace {
    async fn register(&self, _id: String, _options: Dict, #[zbus(connection)] bus: &Connection) {
        bus.release_name(NAME).await.unwrap();
        tokio::time::sleep(Duration::from_millis(120)).await;
        self.0.request_name(NAME).await.unwrap();
    }
}

async fn activate(c: &Connection, session: OwnedObjectPath) {
    if case() == "rebound" {
        let shortcuts = vec![(
            "toggle",
            HashMap::from([
                ("description", Value::from("开始或停止听写")),
                ("trigger_description", Value::from("Meta+V")),
            ]),
        )];
        c.emit_signal(
            None::<&str>,
            BASE,
            "org.freedesktop.portal.GlobalShortcuts",
            "ShortcutsChanged",
            &(&session, shortcuts),
        )
        .await
        .unwrap();
    }
    c.emit_signal(
        None::<&str>,
        BASE,
        "org.freedesktop.portal.GlobalShortcuts",
        "Activated",
        &(session, "toggle", 1u64, Dict::new()),
    )
    .await
    .unwrap();
}

#[tokio::test]
async fn stable_shortcut_identity() -> Result<()> {
    let Ok(mode) = std::env::var("VOICE2TEXT_SHORTCUT_TEST_BUS") else {
        for case in [
            "fresh",
            "rebound",
            "saved",
            "legacy",
            "replace",
            "lost-create",
            "lost-list",
            "closed-create",
            "closed-list",
            "closed-bind",
        ] {
            let status = Command::new("dbus-run-session")
                .arg("--")
                .arg(std::env::current_exe()?)
                .args(["stable_shortcut_identity", "--nocapture"])
                .env("VOICE2TEXT_SHORTCUT_TEST_BUS", case)
                .status();
            if matches!(&status, Err(e) if e.kind() == std::io::ErrorKind::NotFound) {
                eprintln!("Skipping isolated D-Bus test without dbus-run-session");
                return Ok(());
            }
            ensure!(status?.success(), "快捷键测试失败 {case}");
        }
        return Ok(());
    };
    let mut builder = zbus::connection::Builder::session()?;
    if mode != "replace" {
        builder = builder.name(NAME)?;
    }
    let registry = (mode != "legacy").then(Registry::default);
    if let Some(mock) = &registry {
        builder = builder.serve_at(BASE, mock.clone())?;
    }
    let bus = builder
        .serve_at(
            BASE,
            Shortcuts {
                registry,
                saved: mode == "saved",
            },
        )?
        .build()
        .await?;
    let _first = if mode == "replace" {
        Some(
            zbus::connection::Builder::session()?
                .name(NAME)?
                .serve_at(BASE, Replace(bus.clone()))?
                .build()
                .await?,
        )
    } else {
        None
    };
    if mode.starts_with("lost-") || mode.starts_with("closed-") {
        let (tx, _rx, _) = crate::desktop::channel();
        let err = tokio::time::timeout(Duration::from_secs(2), shortcuts(tx, 'R'))
            .await?
            .unwrap_err();
        if mode.starts_with("closed-") {
            assert!(err.to_string().contains("会话已关闭"), "{err}");
        }
        return Ok(());
    }
    assert_activated().await
}

pub(in crate::linux) async fn assert_activated() -> Result<()> {
    let (tx, mut rx, _) = crate::desktop::channel();
    let task = tokio::spawn(shortcuts(tx.clone(), 'R'));
    let event = tokio::time::timeout(Duration::from_secs(5), rx.recv()).await?;
    let expected = if case() == "rebound" {
        "Meta+V"
    } else {
        "Ctrl+Shift+K"
    };
    tokio::time::timeout(Duration::from_secs(2), async {
        while tx.keys('R', true).0.as_deref() != Some(expected) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .context("未反映 Portal 实际授权的按键")?;
    drop(rx);
    task.await??;
    assert!(matches!(event, Some(Event::Start(1, false))));
    Ok(())
}
