//! KWin 6 fallback for clients without an accessible node. Query only the
//! active window's PID and opaque ID. No persistent script or config changes.
use super::*;
use std::io::Write;

pub(super) async fn active() -> Result<(u32, String)> {
    let bus = Connection::session().await?;
    let dbus = zbus::fdo::DBusProxy::new(&bus).await?;
    let owner = dbus.get_name_owner("org.kde.KWin".try_into()?).await?;
    let peer = dbus
        .get_connection_unix_process_id(owner.as_str().try_into()?)
        .await?;
    ensure!(
        peer == super::super::seat::compositor()?,
        "窗口管理器不匹配"
    );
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
