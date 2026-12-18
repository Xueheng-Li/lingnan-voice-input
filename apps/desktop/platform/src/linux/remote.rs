//! A keyboard grant belongs to a live Portal session. A restore token is
//! single use and never by itself authorizes sending a key.
use super::wayland;
use anyhow::{Result, ensure};
use ashpd::desktop::{
    PersistMode, Session,
    remote_desktop::{DeviceType, KeyState, RemoteDesktop},
};
use futures_util::StreamExt;
use lingnan_core::insertion::Reason;
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, LazyLock, OnceLock},
    time::Duration,
};
use tokio::{runtime::Handle, sync::watch, time::timeout};

type Portal = RemoteDesktop<'static>;
struct Grant {
    portal: Portal,
    session: Session<'static, Portal>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Idle,
    Requesting,
    Ready,
    Temporary,
    Unavailable,
    Closed,
}
impl Status {
    pub fn label(self) -> &'static str {
        match self {
            Self::Idle => "未授权",
            Self::Requesting => "等待系统授权…",
            Self::Ready => "已授权",
            Self::Temporary => "已授权（本次）",
            Self::Unavailable => "未获授权或服务不可用",
            Self::Closed => "授权已结束",
        }
    }
    pub fn action(self) -> &'static str {
        match self {
            Self::Ready | Self::Temporary => "重新授权",
            _ => "授权自动上屏",
        }
    }
}
pub(super) struct State {
    pub status: Status,
    epoch: usize,
    grant: Option<Arc<Grant>>,
}
impl State {
    fn start(&mut self) -> bool {
        if self.status == Status::Requesting {
            return false;
        }
        self.epoch += 1;
        self.status = Status::Requesting;
        true
    }
    fn end(&mut self, epoch: usize, status: Status) -> bool {
        if self.epoch != epoch {
            return false;
        }
        self.grant = None;
        self.status = status;
        true
    }
}
static STATE: LazyLock<watch::Sender<State>> = LazyLock::new(|| {
    watch::channel(State {
        status: Status::Idle,
        epoch: 0,
        grant: None,
    })
    .0
});
static RUNTIME: OnceLock<Handle> = OnceLock::new();

pub(super) fn subscribe() -> watch::Receiver<State> {
    STATE.subscribe()
}
pub fn status() -> Status {
    STATE.borrow().status
}
pub(super) fn epoch() -> usize {
    let state = STATE.borrow();
    if state.grant.is_some() {
        state.epoch
    } else {
        0
    }
}
fn path() -> Option<PathBuf> {
    std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))
        .filter(|p| p.is_absolute())
        .map(|p| p.join("Voice2Text/remote-desktop.token"))
}
fn save(path: &Path, token: &str) -> Result<()> {
    let dir = path.parent().unwrap();
    fs::create_dir_all(dir)?;
    let mut temp = tempfile::NamedTempFile::new_in(dir)?;
    temp.write_all(token.as_bytes())?;
    temp.persist(path)?;
    Ok(())
}

pub fn init(restore: bool) {
    if !wayland() {
        return;
    }
    RUNTIME.get_or_init(Handle::current);
    if restore && path().is_some_and(|p| p.is_file()) {
        request(true)
    }
}
pub fn authorize() {
    request(false)
}

fn request(restore: bool) {
    let Some(runtime) = RUNTIME.get() else { return };
    let mut old = None;
    if !STATE.send_if_modified(|s| {
        if !s.start() {
            return false;
        }
        old = s.grant.take();
        true
    }) {
        return;
    }
    let id = STATE.borrow().epoch;
    runtime.spawn(async move {
        if let Some(old) = old {
            old.close().await
        }
        let path = path();
        let token = path.as_ref().and_then(|p| {
            let value = fs::read_to_string(p).ok();
            let _ = fs::remove_file(p);
            value
        });
        let token = token.filter(|t| restore && !t.is_empty());
        let result = timeout(Duration::from_secs(6), Grant::new()).await;
        if let Ok(Ok(grant)) = result {
            let grant = Arc::new(grant);
            if grant
                .run(id, token.as_deref(), path.as_deref())
                .await
                .is_ok()
            {
                return;
            }
            grant.close().await;
        }
        STATE.send_if_modified(|s| s.end(id, Status::Unavailable));
    });
}

impl Grant {
    async fn new() -> Result<Self> {
        let portal = RemoteDesktop::new().await?;
        ensure!(
            portal
                .available_device_types()
                .await?
                .contains(DeviceType::Keyboard),
            "键盘不可用"
        );
        let session = portal.create_session().await?;
        Ok(Self { portal, session })
    }
    async fn close(&self) {
        let _ = timeout(Duration::from_secs(1), self.session.close()).await;
    }
    async fn run(
        self: &Arc<Self>,
        id: usize,
        token: Option<&str>,
        path: Option<&Path>,
    ) -> Result<()> {
        let mut closed = timeout(Duration::from_secs(3), self.session.receive_closed()).await??;
        let response = tokio::select! {
            _=closed.next()=>anyhow::bail!("会话已关闭"),
            r=timeout(Duration::from_secs(90),async {
                self.portal.select_devices(&self.session,DeviceType::Keyboard.into(),token,PersistMode::ExplicitlyRevoked).await?.response()?;
                self.portal.start(&self.session,None).await?.response()
            })=>r??,
        };
        ensure!(
            response.devices().contains(DeviceType::Keyboard),
            "未授权键盘"
        );
        let saved = path
            .zip(response.restore_token())
            .is_some_and(|(p, t)| !t.is_empty() && save(p, t).is_ok());
        STATE.send_modify(|s| {
            s.status = if saved {
                Status::Ready
            } else {
                Status::Temporary
            };
            s.grant = Some(self.clone());
        });
        let mut changes = subscribe();
        tokio::select! {
            _=closed.next()=>{STATE.send_if_modified(|s|s.end(id,Status::Closed));},
            _=changes.wait_for(|s|s.epoch!=id || s.grant.is_none())=>(),
        }
        Ok(())
    }
    async fn key(&self, code: i32, state: KeyState) -> bool {
        matches!(
            timeout(
                Duration::from_millis(175),
                self.portal
                    .notify_keyboard_keycode(&self.session, code, state)
            )
            .await,
            Ok(Ok(()))
        )
    }
}

// Called on live::insert's dedicated thread. Always release attempted keys,
// including when a method timed out after the compositor accepted it.
pub(super) fn paste(id: usize, valid: &dyn Fn() -> bool) -> Result<(), Reason> {
    const CTRL: i32 = 29;
    const V: i32 = 47;
    let grant = {
        let state = STATE.borrow();
        if state.epoch != id {
            return Err(Reason::Changed);
        }
        state.grant.clone().ok_or(Reason::Unsupported)?
    };
    let runtime = RUNTIME.get().ok_or(Reason::Unsupported)?;
    let (attempted, ok) = runtime.block_on(async {
        if !valid() {
            return (false, true);
        }
        let ctrl = grant.key(CTRL, KeyState::Pressed).await;
        let attempted = ctrl && valid() && epoch() == id;
        let down = attempted && grant.key(V, KeyState::Pressed).await;
        let up = !attempted || grant.key(V, KeyState::Released).await;
        let released = grant.key(CTRL, KeyState::Released).await;
        (attempted, ctrl && released && (!attempted || (down && up)))
    });
    if !ok {
        STATE.send_if_modified(|s| s.end(id, Status::Closed));
        runtime.spawn(async move { grant.close().await });
        return Err(if attempted {
            Reason::Partial
        } else {
            Reason::Unsupported
        });
    }
    if !attempted {
        return Err(Reason::Changed);
    }
    Ok(())
}

#[test]
fn grant_epochs_reject_stale_close_and_duplicate_request() {
    let mut s = State {
        status: Status::Idle,
        epoch: 0,
        grant: None,
    };
    assert!(s.start());
    assert!(!s.start());
    assert!(s.end(1, Status::Unavailable));
    assert!(s.start());
    assert!(!s.end(1, Status::Closed));
    assert_eq!(s.status, Status::Requesting);
    assert!(s.end(2, Status::Closed));
    assert!(s.grant.is_none());
}
#[test]
fn token_rotates_privately() {
    use std::os::unix::fs::PermissionsExt;
    let d = tempfile::tempdir().unwrap();
    let p = d.path().join("voice/token");
    for token in ["first", "second"] {
        save(&p, token).unwrap();
        assert_eq!(fs::read_to_string(&p).unwrap(), token);
        assert_eq!(p.metadata().unwrap().permissions().mode() & 0o077, 0);
    }
}

#[cfg(test)]
mod tests;
