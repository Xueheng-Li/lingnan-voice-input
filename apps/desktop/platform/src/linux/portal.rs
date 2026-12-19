use crate::desktop::{Event, Events, Surface};
use anyhow::{Context, Result, bail, ensure};
use ashpd::desktop::{
    Response, ResponseError,
    global_shortcuts::{
        Activated, BindShortcuts, ListShortcuts, NewShortcut, Shortcut, ShortcutsChanged,
    },
};
use futures_util::StreamExt;
use serde::{Serialize, de::DeserializeOwned};
use std::{collections::HashMap, time::Duration};
use tokio::sync::{Mutex, OnceCell};
use zbus::{
    Connection, Proxy,
    fdo::{DBusProxy, NameOwnerChangedStream},
    names::OwnedUniqueName,
    proxy::SignalStream,
    zvariant::{OwnedObjectPath, OwnedValue, Type, Value},
};

pub(super) const NAME: &str = "org.freedesktop.portal.Desktop";
pub(super) const BASE: &str = "/org/freedesktop/portal/desktop";
const APP_ID: &str = "lingnan-voice-input";
const SHORTCUTS: &str = "org.freedesktop.portal.GlobalShortcuts";
pub(super) const REMOTE: &str = "org.freedesktop.portal.RemoteDesktop";
const TOGGLE: &str = "toggle";
pub(super) type Results = HashMap<String, OwnedValue>;

// Both portals share one peer. Register once per service owner, before
// issuing either CreateSession. Transport failures must never become a
// cached "legacy portal" result.
async fn register(connection: &Connection, owner: &OwnedUniqueName) -> Result<bool> {
    static REGISTRATION: Mutex<Option<(OwnedUniqueName, bool)>> = Mutex::const_new(None);
    let mut state = REGISTRATION.lock().await;
    if let Some((previous, registered)) = state.as_ref()
        && previous == owner
    {
        return Ok(*registered);
    }
    // ashpd::AppID rejects single-component desktop IDs accepted by XDP.
    let registered = match connection
        .call_method(
            Some(owner),
            BASE,
            Some("org.freedesktop.host.portal.Registry"),
            "Register",
            &(APP_ID, HashMap::<&str, Value>::new()),
        )
        .await
    {
        Ok(_) => true,
        Err(zbus::Error::MethodError(name, detail, _))
            if matches!(
                name.as_str(),
                "org.freedesktop.DBus.Error.UnknownInterface"
                    | "org.freedesktop.DBus.Error.UnknownMethod"
                    | "org.freedesktop.portal.Error.Failed"
            ) =>
        {
            eprintln!("Portal 未注册 {APP_ID}，沿用系统识别的应用身份：{name} {detail:?}");
            false
        }
        Err(e) => return Err(e.into()),
    };
    *state = Some((owner.clone(), registered));
    Ok(registered)
}

fn portal_path(connection: &Connection, kind: &str, token: &str) -> Result<String> {
    let sender = connection
        .unique_name()
        .context("缺少 D-Bus 连接名")?
        .trim_start_matches(':')
        .replace('.', "_");
    Ok(format!("{BASE}/{kind}/{sender}/{token}"))
}

fn random_token() -> String {
    format!("lingnan_{:032x}", rand::random::<u128>())
}

// ashpd's constructors always target the well-known name, which may have
// switched owners since registration. Pin requests AND signals to the peer.
pub(super) struct Session {
    pub portal: Proxy<'static>,
    pub session: Proxy<'static>,
}
pub(super) struct Watch {
    pub owner: NameOwnerChangedStream,
    pub closed: SignalStream<'static>,
}

// A restart can leave a gap between releasing the name and acquiring it.
// Subscribe before checking, and do not wait forever for a stopped service.
async fn wait_for_replacement(dbus: &DBusProxy<'_>) -> Result<()> {
    let mut acquired = dbus
        .receive_name_owner_changed_with_args(&[(0, NAME), (1, "")])
        .await?;
    if !dbus.name_has_owner(NAME.try_into()?).await? {
        tokio::time::timeout(Duration::from_millis(600), acquired.next())
            .await
            .context("Portal 服务已断开")?
            .context("D-Bus 已断开")?;
    }
    Ok(())
}

impl Session {
    pub async fn open(interface: &'static str) -> Result<(Self, Watch)> {
        static BUS: OnceCell<Connection> = OnceCell::const_new();
        let bus = BUS.get_or_try_init(Connection::session).await?;
        let dbus = DBusProxy::new(bus).await?;
        if !dbus.name_has_owner(NAME.try_into()?).await? {
            dbus.start_service_by_name(NAME.try_into()?, 0).await?;
        }
        for attempt in 0..3 {
            if attempt > 0 {
                wait_for_replacement(&dbus).await?;
            }
            let mut owner = dbus
                .receive_name_owner_changed_with_args(&[(0, NAME)])
                .await?;
            let peer = match dbus.get_name_owner(NAME.try_into()?).await {
                Err(zbus::fdo::Error::NameHasNoOwner(_)) => continue,
                result => result?,
            };
            let result = tokio::select! {
                biased;
                _ = owner.next() => continue,
                result = Self::create(bus, &peer, interface) => result,
            };
            // Catch a method error racing the bus's NameOwnerChanged signal.
            if dbus.get_name_owner(NAME.try_into()?).await.as_ref().ok() != Some(&peer) {
                continue;
            }
            let (session, closed) = result?;
            return Ok((session, Watch { owner, closed }));
        }
        bail!("Portal 服务已更换")
    }

    async fn create(
        bus: &Connection,
        peer: &OwnedUniqueName,
        interface: &'static str,
    ) -> Result<(Self, SignalStream<'static>)> {
        let registered = register(bus, peer).await?;
        // KDE falls back to the path suffix as its component name only
        // without an app ID. Normal sessions must not be predictable.
        let token = if interface == SHORTCUTS && !registered {
            "lingnan_voice_input".to_owned()
        } else {
            random_token()
        };
        let path = portal_path(bus, "session", &token)?;
        let portal = Proxy::new(bus, peer.clone(), BASE, interface).await?;
        if interface == REMOTE {
            let available: u32 = portal.get_property("AvailableDeviceTypes").await?;
            ensure!(
                available & ashpd::desktop::remote_desktop::DeviceType::Keyboard as u32 != 0,
                "键盘不可用"
            );
        }
        let session = Proxy::new(bus, peer.clone(), path, "org.freedesktop.portal.Session").await?;
        let mut closed = session.receive_signal("Closed").await?;
        let this = Self { portal, session };
        let mut created: Results = tokio::select! {
            biased;
            _ = closed.next() => bail!("Portal 会话已关闭"),
            result = this.request("CreateSession", |mut options| {
                options.insert("session_handle_token", Value::from(token));
                options
            }) => result??,
        };
        let value = created.remove("session_handle").context("缺少会话路径")?;
        let handle = match <&str>::try_from(&value) {
            Ok(path) => OwnedObjectPath::try_from(path.to_owned())?,
            Err(_) => OwnedObjectPath::try_from(value)?,
        };
        ensure!(
            handle.as_str() == this.session.path().as_str(),
            "Portal 会话路径不匹配"
        );
        Ok((this, closed))
    }

    // A Response may arrive before the method reply. Keep denial distinct
    // from transport errors for the single-use keyboard restore token.
    pub async fn request<T: DeserializeOwned + Type, B: Serialize + Type>(
        &self,
        method: &str,
        body: impl FnOnce(HashMap<&'static str, Value<'static>>) -> B,
    ) -> Result<Result<T, ResponseError>> {
        let token = random_token();
        let path = portal_path(self.portal.connection(), "request", &token)?;
        let request = Proxy::new(
            self.portal.connection(),
            self.portal.destination().clone(),
            path.as_str(),
            "org.freedesktop.portal.Request",
        )
        .await?;
        let mut responses = request.receive_signal("Response").await?;
        let options = HashMap::from([("handle_token", Value::from(token))]);
        let handle: OwnedObjectPath = self.portal.call(method, &body(options)).await?;
        ensure!(handle.as_str() == path, "Portal 请求路径不匹配");
        let message = responses.next().await.context("Portal 请求中断")?;
        Ok(match message.body().deserialize::<Response<T>>()? {
            Response::Ok(result) => Ok(result),
            Response::Err(error) => Err(error),
        })
    }

    async fn listen(&self, tx: &Events, key: char) -> Result<()> {
        let handle = self.session.path();
        let mut down = self.portal.receive_signal("Activated").await?;
        let mut changed = self.portal.receive_signal("ShortcutsChanged").await?;
        let description = |items: &[Shortcut]| {
            items
                .iter()
                .find(|s| s.id() == TOGGLE)
                .map(|s| s.trigger_description().to_owned())
        };
        let saved: ListShortcuts = self
            .request("ListShortcuts", |options| (handle, options))
            .await??;
        let initial = if let Some(label) = description(saved.shortcuts()) {
            label
        } else {
            let trigger = format!("CTRL+SHIFT+{key}");
            let bindings = vec![
                NewShortcut::new(TOGGLE, "开始或停止听写").preferred_trigger(trigger.as_str()),
            ];
            let response: BindShortcuts = self
                .request("BindShortcuts", |options| (handle, bindings, "", options))
                .await??;
            description(response.shortcuts()).context("未授权全局热键")?
        };
        *tx.portal_key.lock().unwrap() = Some(initial);
        let mut lease = Some(tx.attach(Surface::Hotkey));
        loop {
            tokio::select! {
                msg=changed.next()=>{
                    let event:ShortcutsChanged=msg.context("热键不可用")?.body().deserialize()?;
                    if handle.as_str()==event.session_handle().as_str(){
                        let label=description(event.shortcuts());
                        if label.is_none(){lease.take();}
                        let bound=label.is_some();
                        *tx.portal_key.lock().unwrap()=label;
                        if bound {lease.get_or_insert_with(||tx.attach(Surface::Hotkey));}
                    }
                }
                msg=down.next()=>{
                    let event:Activated=msg.context("热键不可用")?.body().deserialize()?;
                    if lease.is_some() && handle.as_str()==event.session_handle().as_str() && event.shortcut_id()==TOGGLE {
                        tx.emit(Event::Toggle)
                    }
                }
            }
        }
    }
}

pub(super) async fn shortcuts(tx: Events, key: char) -> Result<()> {
    loop {
        let (session, mut watch) = Session::open(SHORTCUTS).await?;
        tokio::select! {
            biased;
            _ = tx.closed() => return Ok(()),
            _ = watch.owner.next() => {
                let bus = DBusProxy::new(session.portal.connection()).await?;
                wait_for_replacement(&bus).await?;
            },
            _ = watch.closed.next() => bail!("全局热键会话已关闭"),
            result = session.listen(&tx,key) => return result,
        }
    }
}

#[cfg(test)]
pub(super) mod tests;
