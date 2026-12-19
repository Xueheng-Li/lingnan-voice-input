//! A keyboard grant belongs to a live Portal session. A restore token is
//! single use and never by itself authorizes sending a key.
use super::{
    portal::{REMOTE, Results, Session, Watch},
    wayland,
};
use anyhow::{Result, ensure};
use ashpd::desktop::{
    PersistMode,
    remote_desktop::{DeviceType, KeyState, SelectedDevices},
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
use zbus::zvariant::Value;

struct Grant(Session);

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
fn load(path: &Path) -> Option<String> {
    use std::{
        io::Read,
        os::unix::fs::{MetadataExt, OpenOptionsExt},
    };
    let mut file = fs::OpenOptions::new()
        .read(true)
        .custom_flags((rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32)
        .open(path)
        .ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file()
        || meta.uid() != rustix::process::geteuid().as_raw()
        || meta.mode() & 0o077 != 0
        || meta.nlink() != 1
        || meta.len() > 4096
    {
        return None;
    }
    let mut value = String::new();
    file.read_to_string(&mut value).ok()?;
    (!value.is_empty() && !value.contains('\0')).then_some(value)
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
    super::accessibility::init();
    RUNTIME.get_or_init(Handle::current);
    if restore && path().and_then(|p| load(&p)).is_some() {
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
        supervise(id, restore).await;
    });
}

// Only retry a transport failure with an unused persistent grant. A
// rejected Start or an explicit Session.Closed ends the attempt.
async fn supervise(mut id: usize, mut restoring: bool) {
    let path = path();
    for delay in [0, 250, 750, 2000, 4000] {
        if delay > 0 {
            tokio::time::sleep(Duration::from_millis(delay)).await;
            if !STATE.send_if_modified(|s| s.epoch == id && s.grant.is_none() && s.start()) {
                return;
            }
            id = STATE.borrow().epoch;
        }
        let token = path.as_deref().and_then(load);
        if restoring && token.is_none() {
            STATE.send_if_modified(|s| s.end(id, Status::Unavailable));
            return;
        }
        if let Ok(Ok((grant, watch))) = timeout(Duration::from_secs(4), Grant::new()).await {
            let grant = Arc::new(grant);
            let outcome = grant
                .run(id, token.as_deref(), path.as_deref(), watch)
                .await;
            if matches!(outcome, Ok(false)) {
                return;
            }
            if outcome.is_err() {
                grant.close().await;
                STATE.send_if_modified(|s| s.end(id, Status::Unavailable));
                return;
            }
        }
        if !STATE.send_if_modified(|s| s.end(id, Status::Unavailable)) {
            return;
        }
        if path.as_deref().and_then(load).is_none() {
            return;
        }
        restoring = true;
    }
}
impl Grant {
    async fn new() -> Result<(Self, Watch)> {
        let (session, watch) = Session::open(REMOTE).await?;
        Ok((Self(session), watch))
    }
    async fn close(&self) {
        let _ = timeout(
            Duration::from_secs(1),
            self.0.session.call::<_, _, ()>("Close", &()),
        )
        .await;
    }
    async fn start(&self, token: Option<&str>, path: Option<&Path>) -> Result<SelectedDevices> {
        let handle = self.0.session.path();
        let selected = self
            .0
            .request::<Results, _>("SelectDevices", |mut options| {
                options.insert("types", Value::from(DeviceType::Keyboard as u32));
                options.insert(
                    "persist_mode",
                    Value::from(PersistMode::ExplicitlyRevoked as u32),
                );
                if let Some(token) = token {
                    options.insert("restore_token", Value::from(token.to_owned()));
                }
                (handle, options)
            })
            .await?;
        // Consume only after SelectDevices has replied, never when
        // merely probing connectivity or waiting for a new owner.
        if let Some(p) = path
            && token.is_some()
            && load(p).as_deref() == token
        {
            let _ = fs::remove_file(p);
        }
        selected?;
        Ok(self
            .0
            .request("Start", |options| (handle, "", options))
            .await??)
    }
    async fn run(
        self: &Arc<Self>,
        id: usize,
        token: Option<&str>,
        path: Option<&Path>,
        mut watch: Watch,
    ) -> Result<bool> {
        let response = tokio::select! {
            biased;
            _ = watch.owner.next() => return Ok(true),
            _ = watch.closed.next() => anyhow::bail!("会话已关闭"),
            result = timeout(Duration::from_secs(90), self.start(token,path)) => result??,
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
            biased;
            _=watch.owner.next()=>Ok(true),
            _=watch.closed.next()=>{
                if STATE.send_if_modified(|s|s.end(id,Status::Closed)) && let Some(p)=path
                    && saved && load(p).as_deref()==response.restore_token(){
                    let _=fs::remove_file(p);
                }
                Ok(false)
            },
            _=changes.wait_for(|s|s.epoch!=id || s.grant.is_none())=>{
                let state=STATE.borrow();
                Ok(state.epoch==id && state.status==Status::Unavailable)
            },
        }
    }
    async fn key(&self, code: i32, state: KeyState) -> bool {
        matches!(
            timeout(
                Duration::from_millis(175),
                self.0.portal.call::<_, _, ()>(
                    "NotifyKeyboardKeycode",
                    &(self.0.session.path(), Results::new(), code, state)
                )
            )
            .await,
            Ok(Ok(()))
        )
    }
}

// Called on live::insert's dedicated thread. Always release attempted keys,
// including when a method timed out after the compositor accepted it.
pub(super) fn paste(
    id: usize,
    terminal: bool,
    valid: &dyn Fn() -> bool,
    begin: impl FnOnce(),
) -> Result<(), Reason> {
    const CTRL: i32 = 29;
    const SHIFT: i32 = 42;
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
        let shift = ctrl && terminal;
        let modifiers = ctrl && (!shift || grant.key(SHIFT, KeyState::Pressed).await);
        let attempted = modifiers && valid() && epoch() == id;
        if attempted {
            begin();
        }
        let down = attempted && grant.key(V, KeyState::Pressed).await;
        let up = !attempted || grant.key(V, KeyState::Released).await;
        let shift_up = !shift || grant.key(SHIFT, KeyState::Released).await;
        let released = grant.key(CTRL, KeyState::Released).await;
        (
            attempted,
            modifiers && shift_up && released && (!attempted || (down && up)),
        )
    });
    if !ok {
        STATE.send_if_modified(|s| s.end(id, Status::Unavailable));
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

#[test]
fn reject_unsafe_restore_token_files() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("token");
    save(&file, "private").unwrap();
    assert_eq!(load(&file).as_deref(), Some("private"));
    let link = dir.path().join("alias");
    symlink(&file, &link).unwrap();
    assert_eq!(load(&link), None);
    fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(load(&file), None);
}
