//! Require a focused editable AT-SPI widget and a live lock monitor.
//! Wayland also requires a portal grant.
use super::{accessibility, clipboard::Transfer};
use anyhow::{Context, Result, ensure};
use futures_util::StreamExt;
use lingnan_core::insertion::Reason;
use std::{
    sync::{Arc, Condvar, Mutex, OnceLock, mpsc},
    time::Duration,
};
use tokio::{runtime::Handle, time::timeout};
use zbus::{
    Connection, MatchRule, MessageStream, Proxy,
    connection::Builder,
    message::{Sequence, Type},
    zvariant::{OwnedObjectPath, OwnedValue},
};

const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
const REGISTRY: &str = "org.a11y.atspi.Registry";
const OBJECT: &str = "org.a11y.atspi.Event.Object";
type Node = (String, OwnedObjectPath);
static RUNTIME: OnceLock<Handle> = OnceLock::new();
#[derive(Default)]
struct Focus {
    generation: usize,
    locked: Option<bool>,
    role: Option<u32>,
    window: Option<(u32, String)>,
    probing: bool,
    // Keep one successful whole-field Firefox receipt until the next
    // mutation, loss of focus or transaction. Its listener stays armed.
    known: Option<Receipt>,
    target: Option<(Connection, Node)>,
}
impl Focus {
    fn invalidate(&mut self) {
        self.generation += 1;
        self.target = None;
        self.known = None;
        self.role = None;
        self.window = None;
        if accessibility::writable() {
            accessibility::WRITABLE.send_replace(false);
        }
    }
    fn bind(&mut self, c: &Connection, node: Node) {
        self.target = Some((c.clone(), node.clone()));
        if super::wayland() {
            // UI hint only. Check the role without blocking focus events or
            // allowing a late reply to revive a previous widget.
            tokio::spawn(inspect(c.clone(), node, self.generation));
        }
    }
    fn lock(&mut self, value: Option<bool>) {
        if self.locked != value {
            self.invalidate();
            self.locked = value;
            self.probing = value == Some(false);
        }
    }
    fn portal(&self, generation: usize) -> Result<(), Reason> {
        match self.locked {
            Some(true) => Err(Reason::Secure),
            None => Err(Reason::Unknown),
            Some(false) if self.role == Some(PASSWORD) => Err(Reason::Secure),
            Some(false) if self.probing => Err(Reason::Unknown),
            Some(false) if generation != self.generation => Err(Reason::Changed),
            Some(false) => Ok(()),
        }
    }
    fn current(&self) -> Result<&(Connection, Node), Reason> {
        if self.locked == Some(true) {
            return Err(Reason::Secure);
        }
        if self.locked.is_none() {
            return Err(Reason::Unknown);
        }
        self.target.as_ref().ok_or(Reason::Unknown)
    }
}
static CURRENT: std::sync::LazyLock<Mutex<Focus>> = std::sync::LazyLock::new(Default::default);

async fn access(c: &Connection, n: &Node, method: &str) -> Result<zbus::Message> {
    Ok(
        c.call_method(Some(n.0.as_str()), &n.1, Some(ACCESSIBLE), method, &())
            .await?,
    )
}
async fn owner_pid(c: &Connection, node: &Node) -> Result<u32> {
    Ok(zbus::fdo::DBusProxy::new(c)
        .await?
        .get_connection_unix_process_id(node.0.as_str().try_into()?)
        .await?)
}
async fn state(c: &Connection, n: &Node) -> Result<u32> {
    let flags: Vec<u32> = access(c, n, "GetState").await?.body().deserialize()?;
    flags.first().copied().context("无焦点状态")
}
const PASSWORD: u32 = 40;
const TERMINAL: u32 = 60;
const FOCUSED: u32 = 1 << 12;
const EDITABLE: u32 = 1 << 7;
fn classify(role: u32, flags: u32) -> Result<(), Reason> {
    if role == PASSWORD {
        return Err(Reason::Secure);
    }
    if flags & FOCUSED == 0 {
        return Err(Reason::Unknown);
    }
    if role == TERMINAL {
        return Err(Reason::Unsupported);
    }
    // TEXT, ENTRY. Positive evidence is required even for stop-time copy.
    if !matches!(role, 61 | 79) || flags & EDITABLE == 0 {
        return Err(Reason::Unknown);
    }
    Ok(())
}
async fn verify(c: &Connection, n: &Node) -> Result<Result<(), Reason>> {
    let role: u32 = access(c, n, "GetRole").await?.body().deserialize()?;
    let flags = state(c, n).await?;
    Ok(classify(role, flags))
}
fn query<T: Send + 'static>(
    future: impl Future<Output = Result<T>> + Send + 'static,
) -> Result<T, Reason> {
    let (tx, rx) = mpsc::channel();
    RUNTIME.get().ok_or(Reason::Unknown)?.spawn(async move {
        if let Ok(Ok(value)) = timeout(Duration::from_millis(85), future).await {
            let _ = tx.send(value);
        }
    });
    rx.recv_timeout(Duration::from_millis(100))
        .map_err(|_| Reason::Unknown)
}
mod kwin;

// Compare the running image to the installed inode, never argv[0] or comm.
fn system_binary(pid: u32, path: &str) -> std::io::Result<bool> {
    use std::{fs, os::unix::fs::MetadataExt};
    let installed = fs::metadata(path)?;
    let running = fs::metadata(format!("/proc/{pid}/exe"))?;
    Ok(installed.uid() == 0
        && installed.mode() & 0o022 == 0
        && (installed.dev(), installed.ino()) == (running.dev(), running.ino()))
}
fn kde_editor(pid: u32) -> bool {
    ["/usr/bin/kate", "/usr/bin/kwrite"]
        .iter()
        .any(|p| system_binary(pid, p).unwrap_or(false))
}
fn firefox(pid: u32) -> bool {
    [
        "/usr/lib/firefox-esr/firefox-esr",
        "/usr/lib/firefox/firefox",
        "/usr/lib64/firefox/firefox",
    ]
    .iter()
    .any(|p| system_binary(pid, p).unwrap_or(false))
}
pub(super) fn portal_snapshot() -> Result<(usize, u32), Reason> {
    let (generation, target) = {
        let f = CURRENT.lock().unwrap();
        f.portal(f.generation)?;
        let target = f.current()?;
        (f.generation, f.window.is_none().then(|| target.clone()))
    };
    let mut editor = None;
    if let Some((c, n)) = target {
        let (role, pid, flags) = query(async move {
            let role: u32 = access(&c, &n, "GetRole").await?.body().deserialize()?;
            if role == PASSWORD {
                return Ok((role, 0, 0));
            }
            let flags = state(&c, &n).await?;
            let pid = owner_pid(&c, &n).await?;
            Ok((role, pid, flags))
        })?;
        let mut f = CURRENT.lock().unwrap();
        f.portal(generation)?;
        f.role = Some(role);
        f.portal(generation)?;
        classify(role, flags)?;
        if !kde_editor(pid) {
            return Ok((generation, pid));
        }
        editor = Some(pid);
    }
    // A missing widget does not authorize arbitrary data-control readers.
    // Detach cleanup from query's timeout so KWin can always unload the script.
    let window = query(async { tokio::spawn(kwin::active()).await? })?;
    let mut f = CURRENT.lock().unwrap();
    f.portal(generation)?;
    // A window alone cannot rule out a password field. Only bind an
    // already verified Kate/KWrite text node. Qt blocks on the pipe until
    // EOF, so subsequent guards check KWin plus the focus/lock epoch.
    if let Some(pid) = editor {
        if window.0 != pid {
            return Err(Reason::Changed);
        }
        f.generation += 1;
        f.window = Some(window.clone());
    } else if f.window.as_ref() != Some(&window) {
        return Err(Reason::Unknown);
    }
    Ok((f.generation, window.0))
}

pub(super) fn terminal(generation: usize) -> bool {
    let f = CURRENT.lock().unwrap();
    f.generation == generation && f.role == Some(TERMINAL)
}

pub(super) fn snapshot() -> Result<(usize, u32), Reason> {
    let (generation, (c, n)) = {
        let f = CURRENT.lock().unwrap();
        (f.generation, f.current()?.clone())
    };
    let (classification, pid) = query(async move {
        let classification = verify(&c, &n).await?;
        let pid = owner_pid(&c, &n).await?;
        Ok((classification, pid))
    })?;
    classification?;
    let f = CURRENT.lock().unwrap();
    f.current()?;
    if generation != f.generation {
        return Err(Reason::Unknown);
    }
    Ok((generation, pid))
}

// A PID identifies the application, not the purpose of a conversion.
// Bracket the first handoff (pipe EOF or SelectionNotify) with replies from the
// same widget on the same bus connection as TextChanged. A completed prefetch
// cannot lend its identity to an independent edit on a later event-loop turn.
#[derive(Default)]
struct Evidence<S> {
    reads: u8,
    first_change: Option<S>,
    handoff: Option<(S, S)>,
    changed: Option<S>,
    previous: Option<S>,
    last: Option<S>,
}

impl<S: Ord + Copy> Evidence<S> {
    fn first_read(&mut self) -> bool {
        // A second conversion makes the first one a possible prefetch.
        self.reads = self.reads.saturating_add(1);
        self.reads == 1
    }
    fn insert(&mut self, at: S) {
        self.changed = Some(at);
        self.previous = self.last.replace(at);
    }
    fn confirmed(&self) -> bool {
        // TextChanged is ordered on a single stream. An independent edit
        // before the first read is harmless, but two matches after it aren't.
        matches!((self.reads, self.handoff, self.last), (1, Some((start, end)), Some(at))
            if self.first_change.is_none_or(|first|start<first) && self.changed == Some(at) && start < at && at < end && self.previous.is_none_or(|prev| prev < start))
    }
}

mod replacement;
use replacement::Replacement;

pub(super) struct Monitor {
    connection: Connection,
    node: Node,
    evidence: Mutex<Evidence<Sequence>>,
    inserted: Condvar,
    generation: usize,
    gecko: bool,
    qt: bool,
    gnome: bool,
    edit: Option<Replacement>,
}
impl Monitor {
    pub fn web(&self) -> bool {
        self.gecko
    }
    fn confirmed(&self, transfer: &Transfer) -> bool {
        let c = self.connection.clone();
        let n = self.node.clone();
        let edit = self.edit;
        let applied = query(async move {
            ensure!(verify(&c, &n).await?.is_ok(), "焦点变化");
            if let Some(edit) = edit {
                edit.applied(&c, &n).await
            } else {
                Ok(true)
            }
        })
        .unwrap_or(false);
        applied && transfer.pipe_verified() && self.evidence.lock().unwrap().confirmed()
    }
    pub fn insert_direct(
        &self,
        transfer: &Transfer,
        text: &str,
        valid: &dyn Fn() -> bool,
    ) -> Result<(), Reason> {
        let edit = self
            .edit
            .filter(|e| self.gnome && e.direct())
            .ok_or(Reason::Unknown)?;
        let c = self.connection.clone();
        let n = self.node.clone();
        let text = text.to_owned();
        if !valid() {
            return Err(Reason::Changed);
        }
        let handoff = self.begin().ok_or(Reason::Changed)?;
        if !valid() {
            return Err(Reason::Changed);
        }
        let generation = self.generation;
        let deadline = std::time::Instant::now() + Duration::from_millis(85);
        transfer.begin();
        let inserted = query(async move { edit.apply(&c, &n, &text, generation, deadline).await })
            .map_err(|_| Reason::Partial)?;
        handoff.finish();
        inserted.then_some(()).ok_or(Reason::Partial)
    }
    fn marker(&self, before: bool) -> Option<Sequence> {
        let c = self.connection.clone();
        let n = self.node.clone();
        let qt = self.qt && before;
        query(async move {
            if qt {
                // Qt is waiting synchronously for EOF. Fence older messages
                // on the same bus without a round trip to the blocked client.
                return Ok(c
                    .call_method(
                        Some("org.freedesktop.DBus"),
                        "/org/freedesktop/DBus",
                        Some("org.freedesktop.DBus"),
                        "GetId",
                        &(),
                    )
                    .await?
                    .recv_position());
            }
            let reply = access(&c, &n, "GetState").await?;
            let flags: Vec<u32> = reply.body().deserialize()?;
            ensure!(
                flags.first().is_some_and(|f| f & FOCUSED != 0),
                "焦点已变化"
            );
            Ok(reply.recv_position())
        })
        .ok()
    }
    pub fn begin(&self) -> Option<Handoff<'_>> {
        if !self.evidence.lock().unwrap().first_read() {
            return None;
        }
        Some(Handoff(self, self.marker(true)?))
    }
}
pub(super) struct Handoff<'a>(&'a Monitor, Sequence);
impl Handoff<'_> {
    pub fn finish(self) {
        // GTK4 and Gecko commit asynchronously. Their first GetState can
        // overtake TextChanged. Keep the ordinary synchronous bracket for
        // other controls, including GTK3 clipboard prefetch callbacks.
        if self.0.gecko || self.0.gnome {
            // Close the bracket as soon as a matching insertion arrives.
            // Continue watching for conflicting changes until confirmation.
            drop(
                self.0
                    .inserted
                    .wait_timeout_while(
                        self.0.evidence.lock().unwrap(),
                        Duration::from_millis(85),
                        |e| e.last.is_none(),
                    )
                    .unwrap(),
            );
        }
        if let Some(end) = self.0.marker(false) {
            self.0.evidence.lock().unwrap().handoff = Some((self.1, end));
        }
    }
}

pub(super) struct Receipt {
    generation: usize,
    transfer: Transfer,
    expected: Arc<str>,
    listener: tokio::task::JoinHandle<()>,
}
impl Drop for Receipt {
    fn drop(&mut self) {
        self.listener.abort();
    }
}
impl Receipt {
    pub fn confirmed(self) -> bool {
        // An immediate independent edit inside a prefetch callback can
        // look exactly like paste. Keep the draft available for the entire
        // original read window, even when the first match looks convincing.
        std::thread::sleep(self.transfer.remaining());
        if self.transfer.monitor.get().is_some_and(Monitor::web) {
            // Keep monitoring after the source has stopped serving. Never
            // restore an old selection beneath a delayed browser read.
            std::thread::sleep(Duration::from_millis(400));
        }
        let Some(m) = self.transfer.monitor.get() else {
            return false;
        };
        if !m.confirmed(&self.transfer) || self.listener.is_finished() {
            return false;
        }
        let mut f = CURRENT.lock().unwrap();
        if f.generation != self.generation || !m.evidence.lock().unwrap().confirmed() {
            return false;
        }
        if m.gecko && m.edit.is_some_and(Replacement::whole) {
            f.known = Some(self);
        }
        true
    }
}

fn inserted(
    message: &zbus::Message,
    expected: &str,
    edit: Option<Replacement>,
    diff: &mut Option<replacement::Diff>,
) -> bool {
    let Ok((kind, at, len, data)) = message
        .body()
        .deserialize_unchecked::<(String, i32, i32, OwnedValue)>()
    else {
        *diff = None;
        return false;
    };
    let Ok(data) = <&str>::try_from(&data) else {
        *diff = None;
        return false;
    };
    if let Some(d) = diff {
        if let Some(done) = d.change(&kind, at, len, data) {
            return done;
        }
        *diff = None;
    }
    kind.starts_with("insert") && edit.is_none_or(|e| e.covers(at, len)) && data == expected
}

pub(super) fn arm(generation: usize, text: &str, transfer: Transfer) -> Result<Receipt, Reason> {
    let (c, node) = {
        let f = CURRENT.lock().unwrap();
        if f.generation != generation {
            return Err(Reason::Changed);
        }
        f.current()?.clone()
    };
    let expected = Arc::<str>::from(text);
    query(async move {
        let interfaces: Vec<String> = access(&c, &node, "GetInterfaces")
            .await?
            .body()
            .deserialize()?;
        ensure!(
            interfaces.iter().any(|i| i == "org.a11y.atspi.Text"),
            "无文本回执"
        );
        let rule = MatchRule::builder()
            .msg_type(Type::Signal)
            .sender(node.0.as_str())?
            .path(node.1.as_str())?
            .interface(OBJECT)?
            .member("TextChanged")?
            .build();
        let mut events = MessageStream::for_match_rule(rule, &c, Some(16)).await?;
        verify(&c, &node)
            .await?
            .map_err(|_| anyhow::anyhow!("无可写文本控件"))?;
        let pid = owner_pid(&c, &node).await?;
        ensure!(pid == transfer.pid, "控件所属进程已变化");
        let gecko = firefox(pid);
        let qt = kde_editor(pid);
        let gnome = node.1.as_str().starts_with("/org/gnome/TextEditor/a11y/")
            && interfaces
                .iter()
                .any(|i| i == "org.a11y.atspi.EditableText");
        if gnome {
            let session = Connection::session().await?;
            let owner = zbus::fdo::DBusProxy::new(&session)
                .await?
                .get_connection_unix_process_id("org.gnome.TextEditor".try_into()?)
                .await?;
            ensure!(owner == pid, "编辑器进程不匹配");
        }
        let edit = if gecko || gnome {
            Some(Replacement::capture(&c, &node, &expected).await?)
        } else {
            None
        };
        // Subscribe before transferring the old proof so there is no gap.
        let prior = {
            let mut f = CURRENT.lock().unwrap();
            ensure!(f.generation == generation, "焦点已变化");
            f.known.take()
        };
        let mut diff = prior.and_then(|old| {
            let last = old.transfer.monitor.get()?;
            if !gecko
                || old.generation != generation
                || last.node != node
                || old.listener.is_finished()
                || !last.evidence.lock().unwrap().confirmed()
            {
                return None;
            }
            replacement::Diff::new(edit?, &old.expected, &expected)
        });
        transfer
            .monitor
            .set(Monitor {
                edit,
                gecko,
                qt,
                gnome,
                connection: c,
                node,
                evidence: Mutex::default(),
                inserted: Condvar::new(),
                generation,
            })
            .map_err(|_| anyhow::anyhow!("重复监听"))?;
        let monitor = transfer.monitor.clone();
        let draft = expected.clone();
        let listener = tokio::spawn(async move {
            let monitor = monitor.get().unwrap();
            while let Some(Ok(event)) = events.next().await {
                let mut focus = CURRENT.lock().unwrap();
                if focus.generation != generation {
                    break;
                }
                if focus.known.take().is_some() {
                    // A mutation between transactions invalidates the old proof.
                    break;
                }
                let mut evidence = monitor.evidence.lock().unwrap();
                if monitor.gecko || monitor.gnome {
                    evidence.first_change.get_or_insert(event.recv_position());
                }
                evidence.changed = Some(event.recv_position());
                if inserted(&event, &draft, monitor.edit, &mut diff) {
                    evidence.insert(event.recv_position());
                    monitor.inserted.notify_one();
                }
            }
        });
        Ok(Receipt {
            generation,
            transfer,
            listener,
            expected,
        })
    })
}

// Only examine roles and state. Never fetch accessible names or field values.
async fn initial(c: &Connection) -> Result<Node> {
    let mut queue = std::collections::VecDeque::from([(
        (
            REGISTRY.into(),
            OwnedObjectPath::try_from("/org/a11y/atspi/accessible/root")?,
        ),
        0,
    )]);
    // Kate has hundreds of menu items before its deeply nested editor.
    // Prefer descendants of focused containers but never accept a filler.
    for _ in 0..2048 {
        let (node, depth) = queue.pop_front().context("无焦点")?;
        let mut priority = false;
        if depth >= 2 {
            let Ok(flags) = state(c, &node).await else {
                continue;
            };
            if flags & FOCUSED != 0 {
                priority = true;
                let role: u32 = access(c, &node, "GetRole").await?.body().deserialize()?;
                if matches!(role, PASSWORD | TERMINAL | 61 | 79) {
                    return Ok(node);
                }
            }
            if depth == 2 && flags & (1 << 1) == 0 {
                continue;
            }
        }
        if let Ok(msg) = access(c, &node, "GetChildren").await {
            let children: Vec<Node> = msg.body().deserialize()?;
            for child in children.into_iter().take(512) {
                if priority {
                    queue.push_front((child, depth + 1));
                } else {
                    queue.push_back((child, depth + 1));
                }
            }
        }
    }
    anyhow::bail!("无法核验初始焦点")
}
async fn inspect(c: Connection, node: Node, generation: usize) {
    let checked = timeout(Duration::from_millis(150), verify(&c, &node)).await;
    if matches!(checked, Ok(Ok(Ok(())))) {
        let f = CURRENT.lock().unwrap();
        if f.generation == generation && f.locked == Some(false) {
            accessibility::WRITABLE.send_replace(true);
        }
        return;
    }
    // Firefox can announce a container while loading, then focus a
    // textarea without a second notification. Only rediscover in the same
    // application and focus epoch. Never replace a known password node.
    if matches!(checked, Ok(Ok(Err(Reason::Secure | Reason::Unsupported)))) {
        return;
    }
    let owner = owner_pid(&c, &node);
    if !matches!(timeout(Duration::from_millis(150),owner).await,Ok(Ok(pid)) if firefox(pid)) {
        return;
    }
    for delay in [600, 1500] {
        tokio::time::sleep(Duration::from_millis(delay)).await;
        if CURRENT.lock().unwrap().generation != generation {
            return;
        }
        if let Ok(Ok(candidate)) = timeout(Duration::from_millis(900), initial(&c)).await
            && candidate.0 == node.0
            && matches!(
                timeout(Duration::from_millis(150), verify(&c, &candidate)).await,
                Ok(Ok(Ok(())))
            )
        {
            let mut f = CURRENT.lock().unwrap();
            if f.generation == generation && f.locked == Some(false) && f.role != Some(PASSWORD) {
                f.invalidate();
                f.target = Some((c, candidate));
                accessibility::WRITABLE.send_replace(true);
            }
            return;
        }
    }
}

async fn watch() -> Result<()> {
    let bus = Connection::session().await?;
    let address: String = Proxy::new(&bus, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus")
        .await?
        .call("GetAddress", &())
        .await?;
    let c = Builder::address(address.as_str())?.build().await?;
    let m = MatchRule::builder()
        .msg_type(Type::Signal)
        .interface(OBJECT)?
        .member("StateChanged")?
        .arg(0, "focused")?
        .build();
    let mut events = MessageStream::for_match_rule(m, &c, Some(128)).await?;
    let registry = Proxy::new(&c, REGISTRY, "/org/a11y/atspi/registry", REGISTRY).await?;
    for event in ["object:state-changed:focused", "object:text-changed"] {
        let _: () = registry
            .call("RegisterEvent", &(event, Vec::<String>::new(), ""))
            .await?;
    }
    let mut owner = registry.receive_owner_changed().await?;
    let epoch = CURRENT.lock().unwrap().generation;
    let probe = timeout(Duration::from_millis(900), initial(&c));
    tokio::pin!(probe);
    let mut probing = true;
    loop {
        tokio::select! {
            biased;
            _=owner.next()=>break,
            msg=events.next()=>{
                let event=msg.context("焦点监视中断")??;
                let (_,focused):(String,i32)=event.body().deserialize_unchecked()?;
                let header=event.header();
                let node=(header.sender().context("无来源")?.to_string(),header.path().context("无路径")?.to_owned().into());
                let mut f=CURRENT.lock().unwrap();
                // A late blur from another widget must not erase a known password.
                if super::wayland() && focused == 0 && f.target.as_ref().is_none_or(|(_, n)| *n != node) {
                    continue;
                }
                probing=false;
                f.probing=false;
                f.invalidate();
                if focused!=0{
                    f.bind(&c,node);
                }
            }
            result=&mut probe,if probing=>{
                probing=false;
                let mut f=CURRENT.lock().unwrap();
                f.probing=false;
                if f.generation==epoch && let Ok(Ok(node))=result{
                    f.invalidate();
                    f.bind(&c,node);
                }
            }
        }
    }
    Ok(())
}
mod locks;
async fn monitor() -> Result<()> {
    // Bound setup only. On error or timeout the outer loop keeps the focus
    // unknown and retries with new connections and subscriptions.
    let (locked, mut changes) = timeout(Duration::from_secs(2), async {
        let bus = Connection::session().await?;
        let system = Connection::system().await?;
        locks::observe(&bus, Some(&system)).await
    })
    .await??;
    let mut settings = accessibility::subscribe();
    CURRENT.lock().unwrap().lock(Some(locked));
    loop {
        tokio::select! {
            biased;
            _ = changes.next() => break,
            _ = settings.changed(), if !locked => {
                // Reconnect and reprobe the focused control after a desktop
                // setting change, retaining the live lock subscription.
                let mut f=CURRENT.lock().unwrap();
                f.invalidate();
                f.probing=true;
            }
            _ = watch(), if !locked => {
                if !super::wayland() {
                    break;
                }
                // Losing the listener invalidates every proof, including
                // a bound Qt window. Keep the lock subscription alive.
                {
                    let mut f=CURRENT.lock().unwrap();
                    f.invalidate();
                    f.probing=true;
                }
                tokio::select! {
                    _ = changes.next() => break,
                    _ = tokio::time::sleep(Duration::from_secs(1)) => (),
                }
            },
        }
    }
    Ok(())
}
pub(super) fn start() {
    std::thread::spawn(|| {
        let Ok(rt) = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        else {
            return;
        };
        if RUNTIME.set(rt.handle().clone()).is_err() {
            return;
        }
        rt.block_on(async {
            loop {
                let _ = monitor().await;
                CURRENT.lock().unwrap().lock(None);
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
        });
    });
}
#[test]
fn prefetch_cannot_authorize_a_later_matching_edit() {
    let mut peek = Evidence::default();
    assert!(peek.first_read());
    peek.handoff = Some((10, 20));
    peek.insert(30);
    assert!(!peek.confirmed());

    let mut paste = Evidence::default();
    paste.insert(5); // Independent key before the conversion.
    assert!(paste.first_read());
    paste.insert(15);
    assert!(!paste.confirmed()); // Still waiting for the widget's reply.
    paste.handoff = Some((10, 20));
    assert!(paste.confirmed());
    paste.changed = Some(16); // Deletion or unrelated rewrite, even inside the bracket.
    assert!(!paste.confirmed());
    paste.insert(30); // A second insertion, e.g. from cached clipboard data.
    assert!(!paste.confirmed());

    let mut repeated = Evidence::default();
    assert!(repeated.first_read());
    repeated.handoff = Some((10, 20));
    repeated.insert(15);
    assert!(!repeated.first_read());
    assert!(!repeated.confirmed());
}

#[test]
fn privacy_requires_positive_fresh_evidence() {
    let mut f = Focus::default();
    assert!(matches!(f.current(), Err(Reason::Unknown)));
    f.lock(Some(false));
    assert!(matches!(f.current(), Err(Reason::Unknown)));
    assert_eq!(classify(20, FOCUSED | EDITABLE), Err(Reason::Unknown));
    assert_eq!(classify(40, FOCUSED | EDITABLE), Err(Reason::Secure));
    assert_eq!(classify(61, EDITABLE), Err(Reason::Unknown));
    assert_eq!(classify(61, FOCUSED | EDITABLE), Ok(()));
    f.lock(Some(true));
    assert!(matches!(f.current(), Err(Reason::Secure)));
    f.lock(None);
    assert!(matches!(f.current(), Err(Reason::Unknown)));
}

#[test]
fn portal_requires_unlock_and_respects_known_role_and_focus() {
    let mut f = Focus::default();
    assert_eq!(f.portal(0), Err(Reason::Unknown));
    f.lock(Some(false));
    let epoch = f.generation;
    assert_eq!(f.portal(epoch), Err(Reason::Unknown));
    f.probing = false;
    assert_eq!(f.portal(epoch), Ok(()));
    f.role = Some(TERMINAL);
    assert_eq!(f.portal(epoch), Ok(()));
    f.role = Some(PASSWORD);
    assert_eq!(f.portal(epoch), Err(Reason::Secure));
    f.invalidate();
    assert_eq!(f.portal(epoch), Err(Reason::Changed));
    f.lock(Some(true));
    assert_eq!(f.portal(f.generation), Err(Reason::Secure));
    f.lock(None);
    assert_eq!(f.portal(f.generation), Err(Reason::Unknown));
    f.lock(Some(false));
    assert_eq!(f.portal(f.generation), Err(Reason::Unknown));
    f.probing = false;
    assert_eq!(f.portal(epoch), Err(Reason::Changed));
    assert_eq!(f.portal(f.generation), Ok(()));
}
