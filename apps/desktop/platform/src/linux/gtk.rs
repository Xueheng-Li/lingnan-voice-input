//! Real GTK integration on a private accessibility bus and display.
//! VOICE2TEXT_GTK_PYTHON should point to a local interpreter with PyGObject.
use super::*;
use std::{
    io::{BufRead, BufReader, Write},
    process::{Command, Stdio},
    time::{Duration, Instant},
};
#[test]
#[ignore = "requires Xvfb, dbus-run-session and GTK 3 PyGObject"]
fn existing_password_and_slow_entry() -> Result<()> {
    let Some(python) = std::env::var_os("VOICE2TEXT_GTK_PYTHON") else {
        eprintln!("Skipping GTK integration without VOICE2TEXT_GTK_PYTHON");
        return Ok(());
    };
    if std::env::var_os("VOICE2TEXT_GTK_CHILD").is_none() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir()?;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))?;
        let result = Command::new("xvfb-run")
            .args(["-a", "dbus-run-session", "--"])
            .arg(std::env::current_exe()?)
            .args([
                "--ignored",
                "existing_password_and_slow_entry",
                "--nocapture",
            ])
            .env_remove("WAYLAND_DISPLAY")
            .env_remove("WAYLAND_SOCKET")
            .env_remove("AT_SPI_BUS_ADDRESS")
            .env("XDG_RUNTIME_DIR", dir.path())
            .env("XDG_SESSION_TYPE", "x11")
            .env("NO_AT_BRIDGE", "0")
            .env("VOICE2TEXT_GTK_CHILD", "1")
            .status()?;
        ensure!(result.success(), "GTK 交付失败");
        return Ok(());
    }
    let mut gtk = Command::new(python)
        .args([
            "-u",
            "-c",
            r#"
import sys,time,gi
gi.require_version('Gtk','3.0')
from gi.repository import Gtk,Gdk,GLib
win=Gtk.Window()
box=Gtk.Box()
secret=Gtk.Entry()
secret.set_visibility(False)
normal=Gtk.Entry()
normal.connect('paste-clipboard',lambda entry:time.sleep(.5))
box.add(secret)
box.add(normal)
win.add(box)
win.show_all()
win.get_window().focus(Gdk.CURRENT_TIME)
secret.grab_focus()
clip=Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
clip.set_text('OLD',-1)
def ready():
    print('password' if secret.has_focus() else 'error')
def command(*args):
    if sys.stdin.readline().strip()=='switch':
        print('private' if not secret.get_text() and clip.wait_for_text()=='OLD' else 'error')
        normal.grab_focus()
        return True
    print(normal.get_text())
    Gtk.main_quit()
    return False
GLib.timeout_add(650,ready)
GLib.timeout_add(10000,Gtk.main_quit)
GLib.io_add_watch(sys.stdin,GLib.IO_IN,command)
Gtk.main()
"#,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut lines = BufReader::new(gtk.stdout.take().unwrap()).lines();
    let input = gtk.stdin.as_mut().unwrap();
    assert_eq!(lines.next().unwrap()?, "password");
    focus::start();
    let wait = |ready: fn(Bound) -> bool| {
        let until = Instant::now() + Duration::from_secs(3);
        loop {
            let target = Native.target();
            if ready(target) {
                return target;
            }
            assert!(Instant::now() < until, "focus {target:?}");
            std::thread::sleep(Duration::from_millis(20));
        }
    };
    let secret = wait(|t| t == Err(Reason::Secure));
    assert_eq!(Native.insert(secret, "NEVER"), Err(Reason::Secure));
    writeln!(input, "switch")?;
    assert_eq!(lines.next().unwrap()?, "private");
    let normal = wait(|t| t.is_ok());
    let start = Instant::now();
    assert_eq!(Native.insert(normal, "NEW"), normal);
    assert!(start.elapsed() >= Duration::from_millis(500));
    assert_eq!(arboard::Clipboard::new()?.get_text()?, "OLD");
    writeln!(input, "check")?;
    assert_eq!(lines.next().unwrap()?, "NEW");
    ensure!(gtk.wait()?.success(), "GTK 控件异常退出");
    assert_eq!(Native.target(), Err(Reason::Unknown));
    Ok(())
}
