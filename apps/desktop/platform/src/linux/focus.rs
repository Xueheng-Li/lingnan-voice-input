//! Bind only to live, focused AT-SPI text objects. A keyboard grant alone
//! provides neither privacy evidence nor a paste acknowledgement.
use anyhow::{Context, Result, ensure};
use futures_util::StreamExt;
use lingnan_core::insertion::Reason;
use std::{
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::Duration,
};
use tokio::{runtime::Handle, time::timeout};
use zbus::{
    Connection, MatchRule, MessageStream, Proxy,
    connection::Builder,
    message::Type,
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
    target: Option<(Connection, Node)>,
    pending: bool,
}
impl Focus {
    fn invalidate(&mut self) {
        self.generation += 1;
        self.target = None;
    }
    fn lock(&mut self, value: Option<bool>) {
        if self.locked != value {
            self.invalidate();
            self.locked = value;
        }
    }
    fn current(&self) -> Result<&(Connection, Node), Reason> {
        if self.locked == Some(true) {
            return Err(Reason::Secure);
        }
        if self.locked.is_none() || self.pending {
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
const FOCUSED: u32 = 1 << 12;
const EDITABLE: u32 = 1 << 7;
fn classify(role: u32, flags: u32) -> Result<(), Reason> {
    if role == 40 {
        return Err(Reason::Secure);
    }
    if flags & FOCUSED == 0 {
        return Err(Reason::Unknown);
    }
    if role == 60 {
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

// A scoped signal match avoids reading unrelated applications' text.
pub(super) struct Receipt(mpsc::Receiver<()>, Arc<AtomicBool>);
impl Receipt {
    pub fn begin(&self) {
        self.1.store(true, Ordering::Release)
    }
    pub fn confirmed(&self) -> bool {
        self.0.recv_timeout(Duration::from_millis(1100)).is_ok()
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
pub(super) fn arm(generation: usize, text: &str) -> Result<Receipt, Reason> {
    let (c, node) = {
        let f = CURRENT.lock().unwrap();
        if f.generation != generation {
            return Err(Reason::Changed);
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
        let (tx, rx) = mpsc::channel();
        let armed = Arc::new(AtomicBool::new(false));
        let started = armed.clone();
        tokio::spawn(async move {
            let _ = timeout(Duration::from_secs(4), async {
                while let Some(Ok(event)) = events.next().await {
                    if CURRENT.lock().unwrap().generation != generation {
                        break;
                    }
                    if started.load(Ordering::Acquire) && inserted(&event, &expected) {
                        let _ = tx.send(());
                        break;
                    }
                }
            })
            .await;
        });
        Ok(Receipt(rx, armed))
    })
}
pub(super) fn unconfirmed() {
    // Do not let a later automatic segment replace an in-flight selection.
    CURRENT.lock().unwrap().pending = true;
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
                probing=false;
                let mut f=CURRENT.lock().unwrap();
                f.invalidate();
                if focused!=0{
                    let header=event.header();
                    let node=(header.sender().context("无来源")?.to_string(),header.path().context("无路径")?.to_owned().into());
                    f.target=Some((c.clone(),node));
                }
            }
            result=&mut probe,if probing=>{
                probing=false;
                let mut f=CURRENT.lock().unwrap();
                if f.generation==epoch && let Ok(Ok(node))=result{
                    f.invalidate();
                    f.target=Some((c.clone(),node));
                }
            }
        }
    }
    Ok(())
}
async fn monitor() -> Result<()> {
    let bus = Connection::session().await?;
    let saver = Proxy::new(
        &bus,
        "org.freedesktop.ScreenSaver",
        "/org/freedesktop/ScreenSaver",
        "org.freedesktop.ScreenSaver",
    )
    .await?;
    let mut changes = saver.receive_signal("ActiveChanged").await?;
    let mut owner = saver.receive_owner_changed().await?;
    let dbus = zbus::fdo::DBusProxy::new(&bus).await?;
    let present = dbus
        .name_has_owner("org.freedesktop.ScreenSaver".try_into()?)
        .await?;
    let locked = if present {
        saver.call("GetActive", &()).await?
    } else {
        false
    };
    CURRENT.lock().unwrap().lock(Some(locked));
    let listener = watch();
    tokio::pin!(listener);
    tokio::select! {
        _=&mut listener=>(),
        _=owner.next()=>(),
        signal=changes.next()=>{
            let active=signal.context("锁屏监视中断")?.body().deserialize()?;
            CURRENT.lock().unwrap().lock(Some(active));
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
