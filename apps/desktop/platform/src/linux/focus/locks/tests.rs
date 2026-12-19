use super::*;
use std::{
    collections::HashMap,
    process::Command,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use zbus::zvariant::Value;

struct Unsupported;
#[zbus::interface(name = "org.freedesktop.ScreenSaver")]
impl Unsupported {
    fn get_active(&self) -> fdo::Result<bool> {
        Err(fdo::Error::NotSupported(
            "GetActive is not supported".into(),
        ))
    }
}

struct Gnome(Arc<AtomicBool>);
#[zbus::interface(name = "org.gnome.ScreenSaver")]
impl Gnome {
    fn get_active(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
}

const PATH: &str = "/org/freedesktop/login1/session/test";
#[derive(Default)]
struct Manager(Arc<AtomicBool>);
#[zbus::interface(name = "org.freedesktop.login1.Manager")]
impl Manager {
    #[zbus(name = "GetSessionByPID")]
    fn get_session_by_pid(&self, pid: u32) -> fdo::Result<OwnedObjectPath> {
        assert_eq!(pid, std::process::id());
        if self.0.swap(false, Ordering::SeqCst) {
            return Err(fdo::Error::Failed("transient lookup failure".into()));
        }
        Ok(PATH.try_into().unwrap())
    }
}

struct Login(Arc<AtomicBool>);
#[zbus::interface(name = "org.freedesktop.login1.Session")]
impl Login {
    #[zbus(property)]
    fn locked_hint(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
}

fn on_private_bus(test: &str) -> Result<bool> {
    if std::env::var_os("VOICE2TEXT_LOCK_TEST_BUS").is_none() {
        let status = Command::new("dbus-run-session")
            .arg("--")
            .arg(std::env::current_exe()?)
            .args([test, "--nocapture"])
            .env("VOICE2TEXT_LOCK_TEST_BUS", "1")
            .status();
        if matches!(&status, Err(e) if e.kind() == std::io::ErrorKind::NotFound) {
            eprintln!("Skipping isolated D-Bus test without dbus-run-session");
            return Ok(false);
        }
        assert!(status?.success());
        return Ok(false);
    }
    Ok(true)
}

async fn assert_hint_invalidates(
    server: &Connection,
    hint: &AtomicBool,
    mut changes: Changes,
) -> Result<()> {
    hint.store(true, Ordering::SeqCst);
    server
        .emit_signal(
            None::<&str>,
            PATH,
            "org.freedesktop.DBus.Properties",
            "PropertiesChanged",
            &(
                SESSION,
                HashMap::from([("LockedHint", Value::from(true))]),
                Vec::<String>::new(),
            ),
        )
        .await?;
    tokio::time::timeout(Duration::from_secs(1), changes.next())
        .await?
        .unwrap();
    Ok(())
}

#[tokio::test]
async fn lock_fallbacks() -> Result<()> {
    if !on_private_bus("lock_fallbacks")? {
        return Ok(());
    }
    let active = Arc::new(AtomicBool::new(false));
    let hint = Arc::new(AtomicBool::new(false));
    let server = zbus::connection::Builder::session()?
        .name(FDO)?
        .name(LOGIN)?
        .serve_at("/org/freedesktop/ScreenSaver", Unsupported)?
        .serve_at("/org/gnome/ScreenSaver", Gnome(active.clone()))?
        .serve_at("/org/freedesktop/login1", Manager::default())?
        .serve_at(PATH, Login(hint.clone()))?
        .build()
        .await?;
    let bus = Connection::session().await?;
    assert!(observe(&bus, None).await.is_err());
    let (locked, changes) = observe(&bus, Some(&bus)).await?;
    assert!(!locked);
    assert_hint_invalidates(&server, &hint, changes).await?;
    assert!(observe(&bus, Some(&bus)).await?.0);

    server.request_name(GNOME).await?;
    assert!(observe(&bus, Some(&bus)).await?.0);
    hint.store(false, Ordering::SeqCst);
    assert!(observe(&bus, None).await.is_err());
    let (locked, mut changes) = observe(&bus, Some(&bus)).await?;
    assert!(!locked);
    active.store(true, Ordering::SeqCst);
    server
        .emit_signal(
            None::<&str>,
            "/org/gnome/ScreenSaver",
            GNOME,
            "ActiveChanged",
            &(true,),
        )
        .await?;
    tokio::time::timeout(Duration::from_secs(1), changes.next())
        .await?
        .unwrap();
    assert!(observe(&bus, Some(&bus)).await?.0);
    active.store(false, Ordering::SeqCst);
    let (locked, mut changes) = observe(&bus, Some(&bus)).await?;
    assert!(!locked);
    server.release_name(GNOME).await?;
    tokio::time::timeout(Duration::from_secs(1), changes.next())
        .await?
        .unwrap();
    Ok(())
}

#[tokio::test]
async fn logind_failure_and_delayed_lock() -> Result<()> {
    if !on_private_bus("logind_failure_and_delayed_lock")? {
        return Ok(());
    }
    let fail = Arc::new(AtomicBool::new(false));
    let hint = Arc::new(AtomicBool::new(false));
    let server = zbus::connection::Builder::session()?
        .name(GNOME)?
        .name(LOGIN)?
        .serve_at("/org/gnome/ScreenSaver", Gnome(Arc::default()))?
        .serve_at("/org/freedesktop/login1", Manager(fail.clone()))?
        .build()
        .await?;
    let bus = Connection::session().await?;
    // The session property is not yet exported. A disconnected system bus
    // cannot install signal matches either. GNOME reports false throughout.
    assert!(observe(&bus, Some(&bus)).await.is_err());
    let disconnected = Connection::session().await?;
    disconnected.clone().close().await?;
    assert!(
        tokio::time::timeout(Duration::from_secs(2), observe(&bus, Some(&disconnected)))
            .await?
            .is_err()
    );
    server.object_server().at(PATH, Login(hint.clone())).await?;

    // A transient GetSessionByPID failure must block both an existing
    // lock and a lock that becomes visible only on the next attempt.
    for initially_locked in [true, false] {
        hint.store(initially_locked, Ordering::SeqCst);
        fail.store(true, Ordering::SeqCst);
        assert!(observe(&bus, Some(&bus)).await.is_err());
        hint.store(true, Ordering::SeqCst);
        assert!(observe(&bus, Some(&bus)).await?.0);
    }

    hint.store(false, Ordering::SeqCst);
    fail.store(true, Ordering::SeqCst);
    assert!(observe(&bus, Some(&bus)).await.is_err());
    let (locked, mut changes) = observe(&bus, Some(&bus)).await?;
    assert!(!locked);
    server
        .emit_signal(None::<&str>, PATH, SESSION, "Lock", &())
        .await?;
    tokio::time::timeout(Duration::from_secs(1), changes.next())
        .await?
        .unwrap();

    let (_, changes) = observe(&bus, Some(&bus)).await?;
    assert_hint_invalidates(&server, &hint, changes).await?;
    assert!(observe(&bus, Some(&bus)).await?.0);
    Ok(())
}
