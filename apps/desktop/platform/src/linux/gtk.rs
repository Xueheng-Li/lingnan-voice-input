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
import sys,gi
gi.require_version('Gtk','3.0')
from gi.repository import Gtk,Gdk,GLib
win=Gtk.Window()
box=Gtk.Box()
secret=Gtk.Entry()
secret.set_visibility(False)
normal=Gtk.Entry()
def delay(entry):
    entry.stop_emission_by_name('paste-clipboard')
    print('queued')
    def paste():
        with entry.handler_block(handler):
            entry.paste_clipboard()
    GLib.timeout_add(500,paste)
handler=normal.connect('paste-clipboard',delay)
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
    cmd=sys.stdin.readline().strip()
    if cmd=='switch':
        print('private' if not secret.get_text() and clip.wait_for_text()=='OLD' else 'error')
        normal.grab_focus()
        return True
    print(normal.get_text())
    if cmd=='next':
        normal.set_text('')
        return True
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
    // Keep servicing independent keystrokes while the real GTK paste is queued.
    let cases = [
        ("NEW", None, false, "NEW"),
        ("1", Some(b'2'), false, "21"),
        ("1", Some(b'1'), false, "11"),
        ("1", Some(b'1'), true, "11"),
    ];
    for (i, (text, key, monitor, expected)) in cases.into_iter().enumerate() {
        let start = Instant::now();
        let elapsed = std::thread::scope(|scope| -> Result<Duration> {
            let insert = scope.spawn(|| {
                let result = Native.insert(normal, text);
                (result, start.elapsed())
            });
            assert_eq!(lines.next().unwrap()?, "queued");
            let queued = Instant::now();
            if monitor {
                // This monitor is a different PID from the GTK target.
                assert!(arboard::Clipboard::new()?.get_text().is_err());
            }
            if let Some(key) = key {
                std::thread::sleep(Duration::from_millis(100).saturating_sub(queued.elapsed()));
                let (c, _) = x11rb::connect(None)?;
                let digit = code(&c, key.into())?;
                for kind in [KEY_PRESS_EVENT, KEY_RELEASE_EVENT] {
                    xtest::fake_input(&c, kind, digit, 0, 0, 0, 0, 0)?.check()?;
                }
            }
            let (result, elapsed) = insert.join().unwrap();
            assert_eq!(result, normal, "expected {expected}, elapsed {elapsed:?}");
            std::thread::sleep(Duration::from_millis(600).saturating_sub(queued.elapsed()));
            Ok(elapsed)
        })?;
        writeln!(
            input,
            "{}",
            if i + 1 == cases.len() { "stop" } else { "next" }
        )?;
        assert_eq!(lines.next().unwrap()?, expected);
        assert!(elapsed >= Duration::from_millis(500));
        assert_eq!(arboard::Clipboard::new()?.get_text()?, "OLD");
    }
    ensure!(gtk.wait()?.success(), "GTK 控件异常退出");
    assert_eq!(Native.target(), Err(Reason::Unknown));
    Ok(())
}
