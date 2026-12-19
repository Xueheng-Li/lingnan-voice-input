//! User-controlled desktop setting, independent of the keyboard portal.
//! An enabled service never substitutes for the focused widget checks.
use anyhow::{Context, Result};
use futures_util::StreamExt;
use std::{
    sync::{LazyLock, Once},
    time::Duration,
};
use tokio::{
    sync::{Notify, watch},
    time::timeout,
};
use zbus::{
    Connection, Proxy,
    zvariant::{OwnedValue, Value},
};

const STATUS: &str = "org.a11y.Status";
const ENABLED: &str = "IsEnabled";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Status {
    Checking,
    Disabled,
    Enabling,
    Enabled,
    Failed,
    Unavailable,
}

impl Status {
    pub fn label(self) -> &'static str {
        match self {
            Self::Checking => "正在检查辅助功能…",
            Self::Disabled => "辅助功能未启用",
            Self::Enabling => "正在启用辅助功能…",
            Self::Enabled => "辅助功能已启用",
            Self::Failed => "辅助功能启用失败",
            Self::Unavailable => "无法检查辅助功能",
        }
    }
    pub fn can_enable(self) -> bool {
        matches!(self, Self::Disabled | Self::Failed)
    }
}

static STATE: LazyLock<watch::Sender<Status>> =
    LazyLock::new(|| watch::channel(Status::Checking).0);
static ENABLE: Notify = Notify::const_new();
pub(super) static WRITABLE: LazyLock<watch::Sender<bool>> =
    LazyLock::new(|| watch::channel(false).0);

pub fn status() -> Status {
    *STATE.borrow()
}
pub fn writable() -> bool {
    *WRITABLE.borrow()
}
pub(super) fn subscribe() -> watch::Receiver<Status> {
    STATE.subscribe()
}

// Only the explicit, separately labelled button may request a write.
pub fn enable() {
    if STATE.send_if_modified(|s| {
        if !s.can_enable() {
            return false;
        }
        *s = Status::Enabling;
        true
    }) {
        ENABLE.notify_one();
    }
}

fn publish(next: Status) {
    STATE.send_if_modified(|s| {
        if *s == next {
            return false;
        }
        *s = next;
        true
    });
}

async fn read(proxy: &Proxy<'_>) -> Result<bool> {
    let value: OwnedValue = timeout(
        Duration::from_secs(2),
        proxy.call("Get", &(STATUS, ENABLED)),
    )
    .await??;
    Ok(bool::try_from(value)?)
}

async fn observe() -> Result<()> {
    let bus = Connection::session().await?;
    let proxy = Proxy::new(
        &bus,
        "org.a11y.Bus",
        "/org/a11y/bus",
        "org.freedesktop.DBus.Properties",
    )
    .await?;
    // Activate the service before watching its owner. Otherwise the initial
    // NameOwnerChanged can cancel the first explicit request as a restart.
    read(&proxy).await?;
    let mut changes = proxy.receive_signal("PropertiesChanged").await?;
    let mut owner = proxy.receive_owner_changed().await?;
    loop {
        let enabled = read(&proxy).await?;
        if enabled {
            publish(Status::Enabled)
        } else if !matches!(status(), Status::Enabling | Status::Failed) {
            publish(Status::Disabled)
        }
        tokio::select! {
            _=owner.next()=>return Ok(()),
            change=changes.next()=>{change.context("辅助功能监视中断")?;},
            _=ENABLE.notified()=>{
                if status()==Status::Enabling {
                    let result=timeout(Duration::from_secs(2),proxy.call::<_,_,()>("Set",&(STATUS,ENABLED,Value::from(true)))).await;
                    // Never report success from a Set reply alone.
                    if !matches!(result,Ok(Ok(()))) || !read(&proxy).await? {
                        publish(Status::Failed);
                    }
                }
            }
        }
    }
}

pub(super) fn init() {
    static START: Once = Once::new();
    START.call_once(|| {
        tokio::spawn(async {
            loop {
                if observe().await.is_err() {
                    publish(Status::Unavailable);
                    tokio::time::sleep(Duration::from_secs(5)).await;
                } else {
                    publish(Status::Checking);
                }
            }
        });
    });
}

#[test]
fn only_explicit_opt_in_from_a_disabled_state_can_write() {
    for status in [
        Status::Checking,
        Status::Enabled,
        Status::Enabling,
        Status::Unavailable,
    ] {
        assert!(!status.can_enable());
    }
    assert!(Status::Disabled.can_enable());
    assert!(Status::Failed.can_enable());
}
