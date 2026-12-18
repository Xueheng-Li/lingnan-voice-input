use crate::desktop::{Event, Events, Surface};
use anyhow::{Context, Result, bail, ensure};
use ashpd::desktop::{
    Response,
    global_shortcuts::{BindShortcuts, GlobalShortcuts, ListShortcuts, NewShortcut},
};
use futures_util::StreamExt;
use serde::{Serialize, de::DeserializeOwned};
use std::collections::HashMap;
use tokio::sync::Mutex;
use zbus::{
    Connection, Proxy,
    fdo::DBusProxy,
    names::OwnedUniqueName,
    zvariant::{OwnedObjectPath, OwnedValue, Type, Value},
};

pub(super) const NAME: &str = "org.freedesktop.portal.Desktop";
pub(super) const BASE: &str = "/org/freedesktop/portal/desktop";
const APP_ID: &str = "lingnan-voice-input";
// KDE uses the session path's last element when it receives an empty app ID.
const SESSION_TOKEN: &str = "lingnan_voice_input";
const TOGGLE: &str = "toggle";

// ashpd 0.12 shares one session connection. Both proxies only query D-Bus
// properties during construction. Serialize registration before either makes
// its first portal call, including after a portal service restart.
pub(super) async fn register(connection: &Connection) {
    if let Err(error) = try_register(connection).await {
        eprintln!("Portal 未注册 {APP_ID}，沿用系统识别的应用身份：{error}");
    }
}

async fn try_register(connection: &Connection) -> zbus::Result<()> {
    static ATTEMPTED: Mutex<Option<OwnedUniqueName>> = Mutex::const_new(None);
    let mut attempted = ATTEMPTED.lock().await;
    let owner = DBusProxy::new(connection)
        .await?
        .get_name_owner(NAME.try_into()?)
        .await?;
    if attempted.as_ref() == Some(&owner) {
        return Ok(());
    }
    // ashpd::AppID rejects single-component desktop IDs accepted by XDP.
    // Once either portal is used, the connection can no longer register.
    let reply = connection
        .call_method(
            Some(&owner),
            BASE,
            Some("org.freedesktop.host.portal.Registry"),
            "Register",
            &(APP_ID, HashMap::<&str, Value>::new()),
        )
        .await;
    *attempted = Some(owner);
    reply?;
    Ok(())
}

fn portal_path(connection: &Connection, kind: &str, token: &str) -> Result<String> {
    let sender = connection
        .unique_name()
        .context("缺少 D-Bus 连接名")?
        .trim_start_matches(':')
        .replace('.', "_");
    Ok(format!("{BASE}/{kind}/{sender}/{token}"))
}

// ashpd's typed CreateSession always generates a random session token and
// its Session constructor is private. Keep request tokens fresh and subscribe
// before the method call, since Response can arrive before the method reply.
async fn request<T: DeserializeOwned + Type, B: Serialize + Type>(
    proxy: &GlobalShortcuts<'_>,
    method: &str,
    body: impl FnOnce(HashMap<&'static str, Value<'static>>) -> B,
) -> Result<T> {
    let token = format!("lingnan_{:032x}", rand::random::<u128>());
    let path = portal_path(proxy.connection(), "request", &token)?;
    let request = Proxy::new(
        proxy.connection(),
        NAME,
        path.as_str(),
        "org.freedesktop.portal.Request",
    )
    .await?;
    let mut responses = request.receive_signal("Response").await?;
    let options = HashMap::from([("handle_token", Value::from(token))]);
    let handle: OwnedObjectPath = proxy.call(method, &body(options)).await?;
    ensure!(handle.as_str() == path, "Portal 请求路径不匹配");
    let message = responses.next().await.context("Portal 请求中断")?;
    match message.body().deserialize::<Response<T>>()? {
        Response::Ok(result) => Ok(result),
        Response::Err(error) => Err(error.into()),
    }
}

pub(super) async fn shortcuts(tx: Events, key: char) -> Result<()> {
    let proxy = GlobalShortcuts::new().await?;
    register(proxy.connection()).await;
    let mut owner = proxy.receive_owner_changed().await?;
    let mut created: HashMap<String, OwnedValue> =
        request(&proxy, "CreateSession", |mut options| {
            options.insert("session_handle_token", Value::from(SESSION_TOKEN));
            options
        })
        .await?;
    // The portal historically returned a string instead of an object path.
    let value = created
        .remove("session_handle")
        .context("缺少热键会话路径")?;
    let handle = match <&str>::try_from(&value) {
        Ok(path) => OwnedObjectPath::try_from(path.to_owned())?,
        Err(_) => OwnedObjectPath::try_from(value)?,
    };
    ensure!(
        handle.as_str() == portal_path(proxy.connection(), "session", SESSION_TOKEN)?,
        "Portal 热键会话路径不匹配"
    );
    let session = Proxy::new(
        proxy.connection(),
        NAME,
        &handle,
        "org.freedesktop.portal.Session",
    )
    .await?;
    let mut closed = session.receive_signal("Closed").await?;
    let mut down = proxy.receive_activated().await?;
    let mut up = proxy.receive_deactivated().await?;
    let saved: ListShortcuts =
        request(&proxy, "ListShortcuts", |options| (&handle, options)).await?;
    if !saved.shortcuts().iter().any(|s| s.id() == TOGGLE) {
        let trigger = format!("CTRL+SHIFT+{key}");
        let bindings =
            vec![NewShortcut::new(TOGGLE, "开始或停止听写").preferred_trigger(trigger.as_str())];
        let response: BindShortcuts = request(&proxy, "BindShortcuts", |options| {
            (&handle, bindings, "", options)
        })
        .await?;
        ensure!(
            response.shortcuts().iter().any(|s| s.id() == TOGGLE),
            "未授权全局热键"
        );
    }
    let _key = tx.attach(Surface::Hotkey);
    loop {
        tokio::select! {
            _ = owner.next() => bail!("全局热键服务已断开"),
            _ = closed.next() => bail!("全局热键会话已关闭"),
            _ = tx.closed() => return Ok(()),
            event = down.next() => {
                let event = event.context("热键不可用")?;
                if handle.as_str() == event.session_handle().as_str() && event.shortcut_id() == TOGGLE {
                    tx.emit(Event::Toggle)
                }
            },
            event = up.next() => { event.context("热键不可用")?; }
        }
    }
}

#[cfg(test)]
pub(super) mod tests;
