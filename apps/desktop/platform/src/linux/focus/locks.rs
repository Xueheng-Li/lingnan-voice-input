//! Subscribe before reading. A signal or service replacement invalidates
//! the entire focus snapshot, including the previous unlocked decision.
use anyhow::{Context, Result};
use futures_util::{
    FutureExt, Stream, StreamExt, future::LocalBoxFuture, stream::FuturesUnordered,
};
use zbus::{Connection, Proxy, fdo, zvariant::OwnedObjectPath};

const FDO: &str = "org.freedesktop.ScreenSaver";
const GNOME: &str = "org.gnome.ScreenSaver";
const LOGIN: &str = "org.freedesktop.login1";
const SESSION: &str = "org.freedesktop.login1.Session";
type Changes = FuturesUnordered<LocalBoxFuture<'static, ()>>;

fn invalidate_on(changes: &Changes, mut stream: impl Stream + Unpin + 'static) {
    changes.push(
        async move {
            stream.next().await;
        }
        .boxed_local(),
    );
}

async fn saver(
    bus: &Connection,
    name: &'static str,
    path: &'static str,
    changes: &Changes,
) -> Result<Option<bool>> {
    let proxy = Proxy::new(bus, name, path, name).await?;
    invalidate_on(changes, proxy.receive_owner_changed().await?);
    if !fdo::DBusProxy::new(bus)
        .await?
        .name_has_owner(name.try_into()?)
        .await?
    {
        return Ok(None);
    }
    invalidate_on(changes, proxy.receive_signal("ActiveChanged").await?);
    match proxy.call("GetActive", &()).await.map_err(fdo::Error::from) {
        Ok(value) => Ok(Some(value)),
        Err(
            fdo::Error::NotSupported(_)
            | fdo::Error::UnknownMethod(_)
            | fdo::Error::UnknownInterface(_)
            | fdo::Error::UnknownObject(_),
        ) => Ok(None),
        Err(e) => Err(e.into()),
    }
}

async fn logind(bus: &Connection, changes: &Changes) -> Result<bool> {
    let manager = Proxy::new(
        bus,
        LOGIN,
        "/org/freedesktop/login1",
        "org.freedesktop.login1.Manager",
    )
    .await?;
    invalidate_on(changes, manager.receive_owner_changed().await?);
    invalidate_on(changes, manager.receive_signal("SessionRemoved").await?);
    let path: OwnedObjectPath = match manager
        .call("GetSessionByPID", &(std::process::id(),))
        .await
    {
        Ok(path) => path,
        // Applications launched by a systemd user service can be outside
        // the session scope. Never substitute an arbitrary active seat.
        Err(zbus::Error::MethodError(name, _, _))
            if name.as_str() == "org.freedesktop.login1.NoSessionForPID" =>
        {
            let id = std::env::var("XDG_SESSION_ID")?;
            manager.call("GetSession", &(id,)).await?
        }
        Err(e) => return Err(e.into()),
    };
    // Lock can precede both LockedHint and the shell's ActiveChanged.
    let session = Proxy::new(bus, LOGIN, &path, SESSION).await?;
    invalidate_on(changes, session.receive_signal("Lock").await?);
    let properties = Proxy::new(bus, LOGIN, path, "org.freedesktop.DBus.Properties").await?;
    invalidate_on(
        changes,
        properties
            .receive_signal_with_args("PropertiesChanged", &[(0, SESSION)])
            .await?,
    );
    let locked: zbus::zvariant::OwnedValue =
        properties.call("Get", &(SESSION, "LockedHint")).await?;
    Ok(bool::try_from(locked)?)
}

pub(super) async fn observe(
    bus: &Connection,
    system: Option<&Connection>,
) -> Result<(bool, Changes)> {
    let system = system.context("无法连接锁屏状态服务")?;
    let changes = Changes::new();
    let freedesktop = saver(bus, FDO, "/org/freedesktop/ScreenSaver", &changes).await?;
    let gnome = saver(bus, GNOME, "/org/gnome/ScreenSaver", &changes).await?;
    // A shell can still report false while locking. Never publish a
    // snapshot without the logind session's live signal subscriptions.
    let hint = logind(system, &changes).await?;
    let locked = hint || freedesktop == Some(true) || gnome == Some(true);
    Ok((locked, changes))
}

#[cfg(test)]
mod tests;
