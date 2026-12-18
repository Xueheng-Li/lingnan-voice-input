//! Exercise the wire protocol on a private session bus, never the user's bus.
use super::*;
use std::{collections::HashMap, process::Command, sync::Mutex};
use zbus::{
    Connection,
    message::Header,
    zvariant::{OwnedObjectPath, OwnedValue, Value},
};
type Dict = HashMap<String, OwnedValue>;
const BASE: &str = "/org/freedesktop/portal/desktop";
const NAME: &str = "org.freedesktop.portal.Desktop";

fn handle(h: &Header<'_>, o: &Dict, kind: &str, key: &str) -> OwnedObjectPath {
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
async fn respond(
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

#[derive(Default)]
struct Log {
    session: Option<OwnedObjectPath>,
    options: Vec<(u32, u32, Option<String>)>,
    keys: Vec<(i32, u32)>,
}
struct Mock(Arc<Mutex<Log>>);
#[zbus::interface(name = "org.freedesktop.portal.RemoteDesktop")]
impl Mock {
    #[zbus(property, name = "version")]
    fn version(&self) -> u32 {
        2
    }
    #[zbus(property)]
    fn available_device_types(&self) -> u32 {
        7
    }
    async fn create_session(
        &self,
        o: Dict,
        #[zbus(header)] h: Header<'_>,
        #[zbus(connection)] c: &Connection,
    ) -> OwnedObjectPath {
        let session = handle(&h, &o, "session", "session_handle_token");
        self.0.lock().unwrap().session = Some(session.clone());
        let result = Dict::from([(
            "session_handle".into(),
            OwnedValue::try_from(Value::from(session.as_str())).unwrap(),
        )]);
        respond(c, h, o, result, 0).await
    }
    async fn select_devices(
        &self,
        _session: OwnedObjectPath,
        o: Dict,
        #[zbus(header)] h: Header<'_>,
        #[zbus(connection)] c: &Connection,
    ) -> OwnedObjectPath {
        self.0.lock().unwrap().options.push((
            u32::try_from(&o["types"]).unwrap(),
            u32::try_from(&o["persist_mode"]).unwrap(),
            o.get("restore_token")
                .map(|v| <&str>::try_from(v).unwrap().to_owned()),
        ));
        respond(c, h, o, Dict::new(), 0).await
    }
    async fn start(
        &self,
        _session: OwnedObjectPath,
        _parent: String,
        o: Dict,
        #[zbus(header)] h: Header<'_>,
        #[zbus(connection)] c: &Connection,
    ) -> OwnedObjectPath {
        let deny = self.0.lock().unwrap().options.len() == 3;
        let result = Dict::from([
            ("devices".into(), 1u32.into()),
            (
                "restore_token".into(),
                OwnedValue::try_from(Value::from("rotated")).unwrap(),
            ),
        ]);
        respond(c, h, o, result, u32::from(deny)).await
    }
    fn notify_keyboard_keycode(
        &self,
        _session: OwnedObjectPath,
        _options: Dict,
        key: i32,
        state: u32,
    ) {
        self.0.lock().unwrap().keys.push((key, state))
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires dbus-run-session"]
async fn isolated_keyboard_portal() -> Result<()> {
    if std::env::var_os("VOICE2TEXT_TEST_BUS").is_none() {
        let dir = tempfile::tempdir()?;
        let status = Command::new("dbus-run-session")
            .arg("--")
            .arg(std::env::current_exe()?)
            .args(["--ignored", "isolated_keyboard_portal", "--nocapture"])
            .env("VOICE2TEXT_TEST_BUS", "1")
            .env("XDG_STATE_HOME", dir.path())
            .env("XDG_SESSION_TYPE", "wayland")
            .status()?;
        ensure!(status.success(), "模拟授权失败");
        return Ok(());
    }
    let log = Arc::new(Mutex::new(Log::default()));
    let c = zbus::connection::Builder::session()?
        .name(NAME)?
        .serve_at(BASE, Mock(log.clone()))?
        .build()
        .await?;
    let path = path().unwrap();
    save(&path, "original")?;
    init(true);
    let wait = |want| async move {
        let mut changes = subscribe();
        timeout(
            Duration::from_secs(4),
            changes.wait_for(|s| s.status == want),
        )
        .await
        .unwrap()
        .unwrap();
    };
    wait(Status::Ready).await;
    assert_eq!(fs::read_to_string(&path)?, "rotated");
    assert_eq!(
        log.lock().unwrap().options,
        [(1, 2, Some("original".to_owned()))]
    );
    let id = epoch();
    tokio::task::spawn_blocking(move || paste(id, &|| true, || {}))
        .await?
        .unwrap();
    assert_eq!(
        log.lock().unwrap().keys,
        [(29, 1), (47, 1), (47, 0), (29, 0)]
    );
    let cancelled = tokio::task::spawn_blocking(move || {
        let pressed = std::cell::Cell::new(false);
        paste(id, &|| !pressed.replace(true), || {
            panic!("cancelled before V")
        })
    })
    .await?;
    assert_eq!(cancelled, Err(Reason::Changed));
    assert_eq!(&log.lock().unwrap().keys[4..], [(29, 1), (29, 0)]);
    c.release_name(NAME).await?;
    wait(Status::Unavailable).await;
    assert_eq!(epoch(), 0);
    assert_eq!(load(&path).as_deref(), Some("rotated"));
    let c = zbus::connection::Builder::session()?
        .name(NAME)?
        .serve_at(BASE, Mock(log.clone()))?
        .build()
        .await?;
    wait(Status::Ready).await;
    assert_ne!(epoch(), id);
    assert_eq!(log.lock().unwrap().keys.len(), 6);
    assert_eq!(
        log.lock().unwrap().options[1],
        (1, 2, Some("rotated".into()))
    );
    let session = log.lock().unwrap().session.clone().unwrap();
    c.emit_signal(
        None::<&str>,
        &session,
        "org.freedesktop.portal.Session",
        "Closed",
        &Dict::new(),
    )
    .await?;
    wait(Status::Closed).await;
    assert_eq!(epoch(), 0);
    authorize();
    wait(Status::Unavailable).await;
    assert!(!path.exists());
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(log.lock().unwrap().options.len(), 3);
    assert_eq!(log.lock().unwrap().options[2], (1, 2, None));
    Ok(())
}
