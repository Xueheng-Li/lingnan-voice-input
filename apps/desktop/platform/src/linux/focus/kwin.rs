//! KWin 6 fallback for clients without an accessible node. Query only the
//! active window's PID and opaque ID. No persistent script or config changes.
use super::*;
use std::{fs, io::Write, os::fd::AsRawFd};

fn field<'a>(status: &'a str, key: &str) -> Option<&'a str> {
    status
        .lines()
        .find_map(|line| line.strip_prefix(key))
        .map(str::trim)
}

fn matches_process(status: &str, name: &str, parent: Option<u32>, uid: u32) -> bool {
    field(status, "Name:") == Some(name)
        && parent.is_none_or(|pid| field(status, "PPid:").and_then(|s| s.parse().ok()) == Some(pid))
        && field(status, "Uid:").is_some_and(|ids| {
            ids.split_whitespace()
                .map(|s| s.parse::<u32>().ok())
                .eq([Some(uid); 4])
        })
}

// Check the bus's original pidfd *after* procfs lookups. A numeric PID can
// be reused, but the descriptor will then report -1, never the replacement.
fn still_alive(creds: &zbus::fdo::ConnectionCredentials, pid: u32) -> Result<bool> {
    let fd = creds.process_fd().context("无进程描述符")?.as_raw_fd();
    let info = fs::read_to_string(format!("/proc/self/fdinfo/{fd}"))?;
    Ok(field(&info, "Pid:").and_then(|s| s.parse().ok()) == Some(pid))
}

async fn verify_compositor(dbus: &zbus::fdo::DBusProxy<'_>, owner: &str) -> Result<()> {
    let child = dbus.get_connection_credentials(owner.try_into()?).await?;
    let pid = child.process_id().context("无进程号")?;
    let uid = rustix::process::geteuid().as_raw();
    ensure!(child.unix_user_id() == Some(uid), "窗口管理器用户不匹配");
    let peer = super::super::seat::compositor()?;
    if pid == peer {
        if child.process_fd().is_some() {
            ensure!(still_alive(&child, pid)?, "窗口管理器进程已变化");
        }
        return Ok(());
    }
    let wrapper = dbus
        .get_connection_credentials("org.kde.KWinWrapper".try_into()?)
        .await?;
    ensure!(
        wrapper.process_id() == Some(peer) && wrapper.unix_user_id() == Some(uid),
        "启动器身份不匹配"
    );
    let parent = fs::read_to_string(format!("/proc/{peer}/status"))?;
    let status = fs::read_to_string(format!("/proc/{pid}/status"))?;
    ensure!(
        matches_process(&parent, "kwin_wayland_wr", None, uid)
            && matches_process(&status, "kwin_wayland", Some(peer), uid)
            && super::system_binary(peer, "/usr/bin/kwin_wayland_wrapper")?,
        "窗口管理器启动链不匹配"
    );
    // Debian's file capability CAP_SYS_NICE hides the child's exe link.
    // Only accept that specific denial behind a verified system wrapper.
    let executable = match super::system_binary(pid, "/usr/bin/kwin_wayland") {
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
            field(&status, "CapEff:") == Some("0000000000800000")
                && fs::read(format!("/proc/{pid}/cmdline"))?
                    .starts_with(b"/usr/bin/kwin_wayland\0--wayland-fd\0")
        }
        other => other?,
    };
    ensure!(
        executable && still_alive(&child, pid)? && still_alive(&wrapper, peer)?,
        "窗口管理器进程已变化"
    );
    Ok(())
}

#[test]
fn wrapper_requires_exact_name_uid_and_direct_parent() {
    let status = "Name:\tkwin_wayland\nPPid:\t953\nUid:\t1000 1000 1000 1000\n";
    let valid = |s: &str| matches_process(s, "kwin_wayland", Some(953), 1000);
    assert!(valid(status));
    assert!(!valid(&status.replace("953", "1953")));
    assert!(!valid(&status.replacen("1000", "1001", 1)));
    assert!(!valid(&status.replace("wayland", "wayland_wr")));
    assert!(
        !super::system_binary(std::process::id(), "/usr/bin/kwin_wayland_wrapper").unwrap_or(false)
    );
}

#[test]
#[ignore = "requires a private kwin_wayland_wrapper session"]
fn isolated_wrapper_identity() -> Result<()> {
    assert_eq!(std::env::var("WAYLAND_DISPLAY")?, "voice2text-editor-test");
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(async {
            let bus = Connection::session().await?;
            let dbus = zbus::fdo::DBusProxy::new(&bus).await?;
            let name = dbus.get_name_owner("org.kde.KWin".try_into()?).await?;
            let pid = dbus
                .get_connection_unix_process_id(name.as_str().try_into()?)
                .await?;
            assert_ne!(pid, super::super::seat::compositor()?);
            verify_compositor(&dbus, name.as_str()).await?;
            let status = fs::read_to_string(format!("/proc/{pid}/status"))?;
            let uid = rustix::process::geteuid().as_raw();
            assert!(!matches_process(
                &status,
                "kwin_wayland",
                None,
                uid.wrapping_add(1)
            ));
            // Even with a matching comm and a genuine parent-child relationship,
            // a renamed executable cannot substitute for the installed image.
            let dir = tempfile::tempdir()?;
            let fake = dir.path().join("kwin_wayland");
            fs::copy("/usr/bin/sleep", &fake)?;
            let mut imposter = std::process::Command::new(fake).arg("5").spawn()?;
            let fake_pid = imposter.id();
            let status = fs::read_to_string(format!("/proc/{fake_pid}/status"))?;
            assert!(matches_process(
                &status,
                "kwin_wayland",
                Some(std::process::id()),
                uid
            ));
            assert!(!super::system_binary(fake_pid, "/usr/bin/kwin_wayland")?);
            let fd = rustix::process::pidfd_open(
                rustix::process::Pid::from_child(&imposter),
                rustix::process::PidfdFlags::empty(),
            )?;
            let creds = zbus::fdo::ConnectionCredentials::default().set_process_fd(fd.into());
            assert!(still_alive(&creds, fake_pid)?);
            imposter.kill()?;
            imposter.wait()?;
            assert!(!still_alive(&creds, fake_pid)?);
            assert!(
                verify_compositor(&dbus, bus.unique_name().unwrap().as_str())
                    .await
                    .is_err()
            );
            Ok(())
        })
}

pub(super) async fn active() -> Result<(u32, String)> {
    let bus = Connection::session().await?;
    let dbus = zbus::fdo::DBusProxy::new(&bus).await?;
    let owner = dbus.get_name_owner("org.kde.KWin".try_into()?).await?;
    verify_compositor(&dbus, owner.as_str()).await?;
    let scripting =
        Proxy::new(&bus, owner.as_str(), "/Scripting", "org.kde.kwin.Scripting").await?;
    let mut events = MessageStream::from(&bus);
    let dest = bus.unique_name().context("无 D-Bus 地址")?;
    let mut file = tempfile::Builder::new().suffix(".js").tempfile()?;
    writeln!(
        file,
        "const w = workspace.activeWindow; if (w) callDBus('{dest}', '/Window', 'org.lingnan.Window', 'Active', String(w.pid), String(w.internalId));"
    )?;
    let path = file.path().to_str().context("无效脚本路径")?;
    let name = format!("voice2text-{}", rand::random::<u64>());
    let id: i32 = scripting.call("loadScript", &(path, &name)).await?;
    ensure!(id >= 0, "无法读取前台窗口");
    let result = timeout(Duration::from_millis(65), async {
        let path = format!("/Scripting/Script{id}");
        let script = Proxy::new(&bus, owner.as_str(), path, "org.kde.kwin.Script").await?;
        let _: () = script.call("run", &()).await?;
        while let Some(event) = events.next().await {
            let event = event?;
            let h = event.header();
            if h.message_type() == Type::MethodCall
                && h.sender().is_some_and(|s| s.as_str() == owner.as_str())
                && h.member().is_some_and(|m| m.as_str() == "Active")
            {
                let (pid, window): (String, String) = event.body().deserialize()?;
                bus.reply(&event.header(), &()).await?;
                let pid = pid.parse::<u32>()?;
                ensure!(
                    pid > 0 && !window.is_empty() && window != "undefined",
                    "无前台窗口"
                );
                return Ok((pid, window));
            }
        }
        anyhow::bail!("无前台窗口")
    })
    .await;
    let _: bool = scripting.call("unloadScript", &(&name,)).await?;
    result?
}
