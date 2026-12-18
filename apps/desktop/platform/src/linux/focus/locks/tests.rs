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
struct Manager;
#[zbus::interface(name = "org.freedesktop.login1.Manager")]
impl Manager {
    #[zbus(name = "GetSessionByPID")]
    fn get_session_by_pid(&self, pid: u32) -> OwnedObjectPath {
        assert_eq!(pid, std::process::id());
        PATH.try_into().unwrap()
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

#[tokio::test]
async fn lock_fallbacks() -> Result<()> {
    if std::env::var_os("VOICE2TEXT_LOCK_TEST_BUS").is_none() {
        let status = Command::new("dbus-run-session")
            .arg("--")
            .arg(std::env::current_exe()?)
            .args(["lock_fallbacks", "--nocapture"])
            .env("VOICE2TEXT_LOCK_TEST_BUS", "1")
            .status();
        if matches!(&status, Err(e) if e.kind() == std::io::ErrorKind::NotFound) {
            eprintln!("Skipping isolated D-Bus test without dbus-run-session");
            return Ok(());
        }
        assert!(status?.success());
        return Ok(());
    }
    let active = Arc::new(AtomicBool::new(false));
    let hint = Arc::new(AtomicBool::new(false));
    let server = zbus::connection::Builder::session()?
        .name(FDO)?
        .name(LOGIN)?
        .serve_at("/org/freedesktop/ScreenSaver", Unsupported)?
        .serve_at("/org/gnome/ScreenSaver", Gnome(active.clone()))?
        .serve_at("/org/freedesktop/login1", Manager)?
        .serve_at(PATH, Login(hint.clone()))?
        .build()
        .await?;
    let bus = Connection::session().await?;
    assert!(observe(&bus, None).await.is_err());
    let (locked, mut changes) = observe(&bus, Some(&bus)).await?;
    assert!(!locked);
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
    assert!(observe(&bus, Some(&bus)).await?.0);

    server.request_name(GNOME).await?;
    assert!(observe(&bus, Some(&bus)).await?.0);
    hint.store(false, Ordering::SeqCst);
    let (locked, mut changes) = observe(&bus, None).await?;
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
