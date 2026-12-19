//! X11 requires positive AT-SPI evidence. On Wayland the portal grant and
//! lock monitor are mandatory, while available focus events can veto delivery.
use super::clipboard::Transfer;
use anyhow::{Context, Result, ensure};
use futures_util::StreamExt;
use lingnan_core::insertion::Reason;
use std::{
    sync::{Mutex, OnceLock, mpsc},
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
    target: Option<(Connection, Node)>,
}
impl Focus {
    fn invalidate(&mut self) {
        self.generation += 1;
        self.target = None;
        self.role = None;
        self.window = None;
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
async fn state(c: &Connection, n: &Node) -> Result<u32> {
    let flags: Vec<u32> = access(c, n, "GetState").await?.body().deserialize()?;
    flags.first().copied().context("无焦点状态")
}
const FILLER: u32 = 20;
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
        (
            f.generation,
            f.target.clone().filter(|_| f.window.is_none()),
        )
    };
    let mut filler_pid = None;
    if let Some((c, n)) = target {
        let (role, pid) = query(async move {
            let role: u32 = access(&c, &n, "GetRole").await?.body().deserialize()?;
            if role == PASSWORD {
                return Ok((role, 0));
            }
            let flags = state(&c, &n).await?;
            ensure!(
                flags & FOCUSED != 0 && (!matches!(role, 61 | 79) || flags & EDITABLE != 0),
                "焦点已改变或只读"
            );
            let pid = zbus::fdo::DBusProxy::new(&c)
                .await?
                .get_connection_unix_process_id(n.0.as_str().try_into()?)
                .await?;
            Ok((role, pid))
        })?;
        let mut f = CURRENT.lock().unwrap();
        f.portal(generation)?;
        f.role = Some(role);
        f.portal(generation)?;
        // Qt can expose only a focused filler. Its GUI thread
        // blocks on pipe EOF during paste, so bind that node to KWin before
        // dispatch. Never discard a widget, in particular a password role.
        if role != FILLER || !kde_editor(pid) {
            return Ok((generation, pid));
        }
        filler_pid = Some(pid);
    }
    // A missing widget does not authorize arbitrary data-control readers.
    // Detach cleanup from query's timeout so KWin can always unload the script.
    let window = query(async { tokio::spawn(kwin::active()).await? })?;
    let mut f = CURRENT.lock().unwrap();
    f.portal(generation)?;
    if filler_pid.is_some_and(|pid| window.0 != pid) {
        return Err(Reason::Changed);
    }
    if f.window.as_ref() != Some(&window) {
        // Keep the filler node for blur invalidation, but never query the
        // blocked Qt process for state while serving its clipboard request.
        if filler_pid.is_some() {
            f.generation += 1;
        } else {
            f.invalidate();
        }
        f.window = Some(window.clone());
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
        let pid = zbus::fdo::DBusProxy::new(&c)
            .await?
            .get_connection_unix_process_id(n.0.as_str().try_into()?)
            .await?;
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
    handoff: Option<(S, S)>,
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
        self.previous = self.last.replace(at);
    }
    fn confirmed(&self) -> bool {
        // TextChanged is ordered on a single stream. An independent edit
        // before the first read is harmless, but two matches after it aren't.
        matches!((self.reads, self.handoff, self.last), (1, Some((start, end)), Some(at))
            if start < at && at < end && self.previous.is_none_or(|prev| prev < start))
    }
}

mod replacement;
use replacement::Replacement;

pub(super) struct Monitor {
    replacement: Option<Mutex<Replacement>>,
    connection: Connection,
    node: Node,
    evidence: Mutex<Evidence<Sequence>>,
    editable: bool,
    asynchronous: bool,
}
impl Monitor {
    fn confirmed(&self, transfer: &Transfer) -> bool {
        if self.evidence.lock().unwrap().confirmed() {
            return true;
        }
        let Some(replacement) = &self.replacement else {
            return false;
        };
        if !transfer.single_drain() {
            return false;
        }
        let evidence = self.evidence.lock().unwrap();
        let Some((start, end)) = evidence.handoff else {
            return false;
        };
        if evidence.reads != 1 || evidence.last.is_some() {
            return false;
        }
        let Some(span) = replacement.lock().unwrap().span(start, end) else {
            return false;
        };
        drop(evidence);
        let c = self.connection.clone();
        let node = self.node.clone();
        query(async move { span.applied(&c, &node).await }).unwrap_or(false)
    }
    pub fn bridge_confirmed(&self) -> bool {
        self.editable && self.evidence.lock().unwrap().confirmed()
    }
    fn marker(&self) -> Option<Sequence> {
        let c = self.connection.clone();
        let n = self.node.clone();
        query(async move {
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
        Some(Handoff(self, self.marker()?))
    }
}
pub(super) struct Handoff<'a>(&'a Monitor, Sequence);
impl Handoff<'_> {
    pub fn finish(self) {
        // GTK4 and Gecko commit asynchronously. Their first GetState can
        // overtake TextChanged. Keep the ordinary synchronous bracket for
        // other controls, including GTK3 clipboard prefetch callbacks.
        if self.0.asynchronous {
            std::thread::sleep(Duration::from_millis(35));
        }
        if let Some(end) = self.0.marker() {
            self.0.evidence.lock().unwrap().handoff = Some((self.1, end));
        }
    }
}

pub(super) struct Receipt {
    generation: usize,
    transfer: Transfer,
    listener: Option<tokio::task::JoinHandle<()>>,
}
impl Drop for Receipt {
    fn drop(&mut self) {
        if let Some(listener) = &self.listener {
            listener.abort();
        }
    }
}
impl Receipt {
    pub fn confirmed(&self) -> bool {
        // An immediate independent edit inside a prefetch callback can
        // look exactly like paste. Keep the draft available for the entire
        // original read window, even when the first match looks convincing.
        std::thread::sleep(self.transfer.remaining());
        let Some(listener) = &self.listener else {
            return self.transfer.single_drain()
                && (kde_editor(self.transfer.pid) || firefox(self.transfer.pid))
                && portal_snapshot() == Ok((self.generation, self.transfer.pid));
        };
        self.transfer
            .monitor
            .get()
            .is_some_and(|m| m.confirmed(&self.transfer))
            && !listener.is_finished()
            && CURRENT.lock().unwrap().generation == self.generation
    }
}
fn inserted(message: &zbus::Message, expected: &str) -> bool {
    let Ok((kind, _, _, data)) = message
        .body()
        .deserialize_unchecked::<(String, i32, i32, OwnedValue)>()
    else {
        return false;
    };
    kind.starts_with("insert") && <&str>::try_from(&data) == Ok(expected)
}
pub(super) fn arm(generation: usize, text: &str, transfer: Transfer) -> Result<Receipt, Reason> {
    let (c, node) = {
        let f = CURRENT.lock().unwrap();
        if f.generation != generation {
            return Err(Reason::Changed);
        }
        if f.window.as_ref().is_some_and(|w| w.0 == transfer.pid)
            && (kde_editor(transfer.pid) || firefox(transfer.pid))
        {
            f.portal(generation)?;
            transfer.watch_pipe();
            return Ok(Receipt {
                generation,
                transfer,
                listener: None,
            });
        }
        f.current()?.clone()
    };
    let expected = text.to_owned();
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
        let editable = verify(&c, &node).await?.is_ok();
        let gecko = editable && firefox(transfer.pid);
        let replacement = if gecko {
            Replacement::capture(&c, &node, &expected)
                .await
                .ok()
                .map(Mutex::new)
        } else {
            None
        };
        if replacement.is_some() {
            transfer.watch_pipe();
        }
        let asynchronous =
            editable && (node.1.as_str().starts_with("/org/gnome/TextEditor/a11y/") || gecko);
        transfer
            .monitor
            .set(Monitor {
                replacement,
                editable,
                asynchronous,
                connection: c,
                node,
                evidence: Mutex::default(),
            })
            .map_err(|_| anyhow::anyhow!("重复监听"))?;
        let monitor = transfer.monitor.clone();
        let listener = tokio::spawn(async move {
            let monitor = monitor.get().unwrap();
            while let Some(Ok(event)) = events.next().await {
                if CURRENT.lock().unwrap().generation != generation {
                    break;
                }
                if let Some(delta) = &monitor.replacement {
                    delta.lock().unwrap().observe(&event, &expected);
                }
                if inserted(&event, &expected) {
                    monitor
                        .evidence
                        .lock()
                        .unwrap()
                        .insert(event.recv_position());
                }
            }
        });
        Ok(Receipt {
            generation,
            transfer,
            listener: Some(listener),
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
    for _ in 0..512 {
        let (node, depth) = queue.pop_front().context("无焦点")?;
        if depth >= 2 {
            let Ok(flags) = state(c, &node).await else {
                continue;
            };
            if flags & FOCUSED != 0 {
                return Ok(node);
            }
            if depth == 2 && flags & (1 << 1) == 0 {
                continue;
            }
        }
        if let Ok(msg) = access(c, &node, "GetChildren").await {
            let children: Vec<Node> = msg.body().deserialize()?;
            queue.extend(
                children
                    .into_iter()
                    .take(512)
                    .map(|child| (child, depth + 1)),
            );
        }
    }
    anyhow::bail!("无法核验初始焦点")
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
    for event in ["object:state-changed:focused", "object:text-changed:insert"] {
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
                    f.target=Some((c.clone(),node));
                }
            }
            result=&mut probe,if probing=>{
                probing=false;
                let mut f=CURRENT.lock().unwrap();
                f.probing=false;
                if f.generation==epoch && let Ok(Ok(node))=result{
                    f.invalidate();
                    f.target=Some((c.clone(),node));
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
    CURRENT.lock().unwrap().lock(Some(locked));
    loop {
        tokio::select! {
            biased;
            _ = changes.next() => break,
            _ = watch(), if !locked => {
                if !super::wayland() {
                    break;
                }
                CURRENT.lock().unwrap().probing = false;
                // Losing accessibility must not drop the lock subscription
                // or erase a known password role. Retry independently.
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
