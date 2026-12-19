//! Monitor one seat independently of the temporary data source, including
//! replacements with exactly the same MIME list and contents.
use super::clipboard::{Reader, Transfer};
use anyhow::{Context, Result, ensure};
use std::{
    os::fd::OwnedFd,
    thread,
    time::{Duration, Instant},
};
use wayland_client::{
    Connection, Dispatch, EventQueue, QueueHandle, delegate_noop, event_created_child,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{wl_registry, wl_seat},
};
use wayland_protocols::ext::data_control::v1::client::{
    ext_data_control_device_v1 as ext, ext_data_control_manager_v1::ExtDataControlManagerV1 as Ext,
    ext_data_control_offer_v1::ExtDataControlOfferV1 as ExtOffer,
    ext_data_control_source_v1 as ext_source,
};
use wayland_protocols_wlr::data_control::v1::client::{
    zwlr_data_control_device_v1 as wlr,
    zwlr_data_control_manager_v1::ZwlrDataControlManagerV1 as Wlr,
    zwlr_data_control_offer_v1::ZwlrDataControlOfferV1 as WlrOffer,
    zwlr_data_control_source_v1 as wlr_source,
};

fn connect() -> Result<Connection> {
    Ok(Connection::connect_to_env().inspect_err(|_| {
        if std::env::var_os("WAYLAND_SOCKET").is_none()
            && let Some(display) = std::env::var_os("WAYLAND_DISPLAY")
            && let Some(dir) = std::env::var_os("XDG_RUNTIME_DIR")
            && std::path::Path::new(&dir)
                .join(display)
                .metadata()
                .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
        {
            eprintln!("[Wayland] wayland_socket_missing");
        }
    })?)
}

pub(super) fn compositor() -> Result<u32> {
    let connection = connect()?;
    let peer = rustix::net::sockopt::socket_peercred(connection.backend().poll_fd())?;
    ensure!(peer.uid == rustix::process::geteuid(), "合成器用户不匹配");
    Ok(peer.pid.as_raw_nonzero().get() as u32)
}

#[derive(Default)]
struct State {
    name: Option<String>,
    revision: u64,
    requests: Vec<OwnedFd>,
    invalid: bool,
    id: u32,
}
impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        s: &mut Self,
        _: &wl_registry::WlRegistry,
        event: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            wl_registry::Event::GlobalRemove { name } if name == s.id => s.invalid = true,
            wl_registry::Event::Global { interface, .. } if interface == "wl_seat" => {
                s.invalid = true
            }
            _ => (),
        }
    }
}
impl Dispatch<wl_seat::WlSeat, ()> for State {
    fn event(
        s: &mut Self,
        _: &wl_seat::WlSeat,
        event: wl_seat::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        if let wl_seat::Event::Name { name } = event {
            s.invalid |= s.name.is_some();
            s.name = Some(name);
        }
    }
}
const TEXT: &[&str] = &[
    "text/plain;charset=utf-8",
    "text/plain",
    "UTF8_STRING",
    "TEXT",
    "STRING",
];
const HINT: &str = "x-kde-passwordManagerHint";

// Data-control supplies a descriptor, not the reader's identity. Match only
// the receiving end of this pipe in the bound process. A proxy, inaccessible
// /proc, or a different client's clipboard manager cannot provide a receipt.
fn target_pipe(pid: u32, fd: &OwnedFd) -> bool {
    use rustix::fs::OFlags;
    use std::{fs, os::unix::fs::MetadataExt};
    let Ok(pipe) = rustix::fs::fstat(fd) else {
        return false;
    };
    if !rustix::fs::FileType::from_raw_mode(pipe.st_mode).is_fifo() {
        return false;
    }
    let Ok(fds) = fs::read_dir(format!("/proc/{pid}/fd")) else {
        return false;
    };
    for f in fds.flatten() {
        if let Ok(meta) = fs::metadata(f.path())
            && meta.dev() == pipe.st_dev
            && meta.ino() == pipe.st_ino
            && let Ok(info) = fs::read_to_string(format!(
                "/proc/{pid}/fdinfo/{}",
                f.file_name().to_string_lossy()
            ))
            && info.lines().any(|line| {
                line.strip_prefix("flags:")
                    .and_then(|flags| u32::from_str_radix(flags.trim(), 8).ok())
                    .is_some_and(|flags| {
                        let flags = OFlags::from_bits_retain(flags);
                        !flags.contains(OFlags::PATH) && flags & OFlags::ACCMODE == OFlags::RDONLY
                    })
            })
        {
            return true;
        }
    }
    false
}

struct Payload {
    transfer: Transfer,
    marker: String,
}
impl Payload {
    fn request(&self, mime: &str, fd: OwnedFd, requests: &mut Vec<OwnedFd>) {
        if TEXT.contains(&mime) {
            // The event source holds no dictation. Only the scoped paste
            // worker can serve a body while its focus guard remains valid.
            if self.transfer.started() && requests.len() < 8 {
                requests.push(fd);
            }
        } else if mime == HINT {
            let _ = write_pipe(&fd, b"secret", &|| true);
        } else if mime == self.marker {
            let _ = write_pipe(&fd, &[1], &|| true);
        }
    }
}

fn serve_body(fd: OwnedFd, transfer: &Transfer, text: &str, valid: &dyn Fn() -> bool) {
    if transfer.serving()
        && target_pipe(transfer.pid, &fd)
        && write_pipe(&fd, text.as_bytes(), &|| valid() && transfer.serving()).is_ok()
    {
        transfer.record_pipe(|| drained(&fd, transfer));
        let handoff = transfer.monitor.get().and_then(|monitor| monitor.begin());
        transfer.complete(Reader::Target);
        drop(fd);
        if let Some(handoff) = handoff {
            handoff.finish();
        }
    }
}

// A successful write can leave the entire draft queued. For a browser
// receipt, require the identified reader to consume it before we send EOF.
fn drained(fd: &OwnedFd, transfer: &Transfer) -> bool {
    let deadline = Instant::now() + Duration::from_millis(85);
    while transfer.serving() && Instant::now() < deadline {
        match rustix::io::ioctl_fionread(fd) {
            Ok(0) => return true,
            Ok(_) => thread::sleep(Duration::from_millis(1)),
            Err(_) => break,
        }
    }
    false
}

#[test]
fn browser_receipt_needs_one_drained_pipe() -> Result<()> {
    use std::io::Read;
    for read in [false, true] {
        let t = Transfer::new(std::process::id());
        t.watch_pipe();
        t.begin();
        let (mut reader, writer) = std::io::pipe()?;
        let fd: OwnedFd = writer.into();
        write_pipe(&fd, b"NEW", &|| true)?;
        if read {
            reader.read_exact(&mut [0; 3])?;
        }
        t.record_pipe(|| drained(&fd, &t));
        assert_eq!(t.pipe_verified(), read);
        t.record_pipe(|| true);
        assert!(!t.pipe_verified());
    }
    Ok(())
}

// A stalled reader must not pin the source thread indefinitely.
fn write_pipe(fd: &OwnedFd, mut bytes: &[u8], valid: &dyn Fn() -> bool) -> Result<()> {
    use rustix::{
        fs::{OFlags, fcntl_getfl, fcntl_setfl},
        io::{Errno, write},
    };
    fcntl_setfl(fd, fcntl_getfl(fd)? | OFlags::NONBLOCK)?;
    let deadline = Instant::now() + Duration::from_millis(550);
    while !bytes.is_empty() {
        ensure!(
            valid() && Instant::now() < deadline,
            "焦点已变化或写入剪贴板超时"
        );
        match write(fd, bytes) {
            Ok(0) => anyhow::bail!("剪贴板未写入"),
            Ok(n) => bytes = &bytes[n..],
            Err(Errno::AGAIN) => thread::sleep(Duration::from_millis(2)),
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}

macro_rules! monitor {
    ($manager:ident, $protocol:ident, $device:ident, $offer:ident, $source:ident, $kind:ident) => {
        impl Dispatch<$source::$kind, Payload> for State {
            fn event(
                s: &mut Self, _: &$source::$kind, event: $source::Event,
                data: &Payload, _: &Connection, _: &QueueHandle<Self>,
            ) {
                match event {
                    $source::Event::Send { mime_type, fd } => data.request(&mime_type, fd, &mut s.requests),
                    $source::Event::Cancelled => s.invalid = true,
                    _ => (),
                }
            }
        }
        delegate_noop!(State: ignore $manager);
        delegate_noop!(State: ignore $offer);
        impl Dispatch<$protocol::$device, ()> for State {
            event_created_child!(State, $protocol::$device, [
                $protocol::EVT_DATA_OFFER_OPCODE => ($offer, ())
            ]);
            fn event(
                s: &mut Self, _: &$protocol::$device, event: $protocol::Event,
                _: &(), _: &Connection, _: &QueueHandle<Self>,
            ) {
                match event {
                    $protocol::Event::Selection { .. } => s.revision += 1,
                    $protocol::Event::Finished => s.invalid = true,
                    _ => (),
                }
            }
        }
    };
}
monitor!(
    Wlr,
    wlr,
    ZwlrDataControlDeviceV1,
    WlrOffer,
    wlr_source,
    ZwlrDataControlSourceV1
);
monitor!(
    Ext,
    ext,
    ExtDataControlDeviceV1,
    ExtOffer,
    ext_source,
    ExtDataControlSourceV1
);

pub(super) struct Seat {
    queue: EventQueue<State>,
    state: State,
    baseline: u64,
    publish: Box<dyn FnOnce(Payload) + Send>,
    pub name: String,
}
fn single(ids: &[u32]) -> Result<u32> {
    let [id] = ids else {
        anyhow::bail!("无法确定唯一输入席位")
    };
    Ok(*id)
}
impl Seat {
    pub fn open() -> Result<Option<Self>> {
        let conn = connect()?;
        let (globals, mut queue) = registry_queue_init::<State>(&conn)?;
        let handle = queue.handle();
        let ids = globals.contents().with_list(|list| {
            list.iter()
                .filter(|g| g.interface == "wl_seat")
                .map(|g| g.name)
                .collect::<Vec<_>>()
        });
        let id = single(&ids)?;
        let seat = globals.bind::<wl_seat::WlSeat, _, _>(&handle, 2..=2, ())?;
        macro_rules! publisher {
            ($manager:ident) => {{
                let device = $manager.get_data_device(&seat, &handle, ());
                Box::new(move |data: Payload| {
                    let marker = data.marker.clone();
                    let source = $manager.create_data_source(&handle, data);
                    for mime in TEXT {
                        source.offer((*mime).into());
                    }
                    source.offer(HINT.into());
                    source.offer(marker);
                    device.set_selection(Some(&source));
                })
            }};
        }
        let publish: Box<dyn FnOnce(Payload) + Send> =
            if let Ok(manager) = globals.bind::<Ext, _, _>(&handle, 1..=1, ()) {
                publisher!(manager)
            } else if let Ok(manager) = globals.bind::<Wlr, _, _>(&handle, 1..=2, ()) {
                publisher!(manager)
            } else {
                return Ok(None);
            };
        let mut state = State {
            id,
            ..Default::default()
        };
        queue.roundtrip(&mut state)?;
        let name = state.name.clone().context("席位未命名")?;
        ensure!(
            !state.invalid && !name.is_empty() && state.revision == 1,
            "无法监视剪贴板"
        );
        Ok(Some(Self {
            baseline: state.revision,
            publish,
            queue,
            state,
            name,
        }))
    }
    pub fn serve(
        mut self,
        transfer: &Transfer,
        marker: &str,
    ) -> Result<impl FnMut(&str, &dyn Fn() -> bool) -> Result<()> + Send> {
        let transfer = transfer.clone();
        (self.publish)(Payload {
            transfer: transfer.clone(),
            marker: marker.into(),
        });
        self.queue.roundtrip(&mut self.state)?;
        Ok(move |text: &str, valid: &dyn Fn() -> bool| {
            self.queue.roundtrip(&mut self.state)?;
            ensure!(!self.state.invalid, "剪贴板已变化");
            for fd in self.state.requests.drain(..) {
                serve_body(fd, &transfer, text, valid);
            }
            Ok(())
        })
    }
    pub fn current(&mut self, writes: u64) -> bool {
        self.queue.roundtrip(&mut self.state).is_ok()
            && !self.state.invalid
            && self.state.revision == self.baseline + writes
    }
}
#[test]
fn reject_missing_or_ambiguous_seats() {
    assert!(single(&[]).is_err());
    assert!(single(&[3, 5]).is_err());
    assert_eq!(single(&[5]).unwrap(), 5);
}

#[test]
fn target_body_transfer_requires_dispatch_and_valid_focus() -> Result<()> {
    use std::io::Read;
    let unrelated = Transfer::new(u32::MAX);
    unrelated.begin();
    let (mut reader, writer) = std::io::pipe()?;
    serve_body(writer.into(), &unrelated, "1", &|| true);
    assert_eq!(reader.read(&mut [0])?, 0);
    assert!(!unrelated.target_read());
    let transfer = Transfer::new(std::process::id());
    let payload = Payload {
        transfer: transfer.clone(),
        marker: "marker".into(),
    };
    let read = |mime: &str, valid: bool| -> Result<Vec<u8>> {
        let (mut reader, writer) = std::io::pipe()?;
        let mut requests = vec![];
        payload.request(mime, writer.into(), &mut requests);
        for fd in requests {
            serve_body(fd, &transfer, "1", &|| valid);
        }
        let mut data = vec![];
        reader.read_to_end(&mut data)?;
        Ok(data)
    };
    assert!(read(TEXT[0], true)?.is_empty());
    transfer.begin();
    assert!(!transfer.target_read());
    assert_eq!(read(HINT, true)?, b"secret");
    assert_eq!(read("marker", true)?, [1]);
    let (reader, writer) = std::io::pipe()?;
    drop(reader);
    serve_body(writer.into(), &transfer, "1", &|| true);
    assert!(read(TEXT[0], false)?.is_empty());
    assert!(!transfer.target_read());
    assert_eq!(read(TEXT[0], true)?, b"1");
    assert!(transfer.target_read());
    assert!(!Transfer::new(transfer.pid).target_read());
    Ok(())
}
