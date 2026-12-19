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

// Add and remove a locked screen saver on the private session bus. Exercise
// the production monitor's owner-change invalidation and resubscription.
fn lock_and_unlock() -> Result<()> {
    struct Locked;
    #[zbus::interface(name = "org.gnome.ScreenSaver")]
    impl Locked {
        fn get_active(&self) -> bool {
            true
        }
    }
    let before = focus::portal_snapshot().unwrap();
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    rt.block_on(async {
        let server = zbus::connection::Builder::session()?
            .name("org.gnome.ScreenSaver")?
            .serve_at("/org/gnome/ScreenSaver", Locked)?
            .build()
            .await?;
        tokio::time::timeout(Duration::from_secs(4), async {
            while focus::portal_snapshot() != Err(Reason::Secure) {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await?;
        assert_eq!(focus::snapshot(), Err(Reason::Secure));
        server.release_name("org.gnome.ScreenSaver").await?;
        tokio::time::timeout(Duration::from_secs(4), async {
            loop {
                if let Ok(after) = focus::portal_snapshot()
                    && focus::snapshot() == Ok(after)
                {
                    assert_ne!(after.0, before.0);
                    assert_eq!(after.1, before.1);
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        })
        .await?;
        eprintln!("private screen saver locked and released, prior focus invalidated");
        Ok(())
    })
}

#[test]
#[ignore = "requires private KWin, GTK 3 PyGObject and a private accessibility bus"]
fn portal_password_delayed_paste_and_recovery() -> Result<()> {
    if !matches!(
        std::env::var("WAYLAND_DISPLAY").as_deref(),
        Ok("voice2text-gtk-test" | "voice2text-gtk-xwayland-test")
    ) {
        return Ok(());
    }
    let mut gtk = Command::new(std::env::var("VOICE2TEXT_GTK_PYTHON")?)
        .args([
            "-u",
            "-c",
            r#"
import sys,gi
gi.require_version("Gtk","3.0")
from gi.repository import Gtk,Gdk,GLib
win=Gtk.Window()
box=Gtk.Box()
secret=Gtk.Entry(visibility=False)
normal=Gtk.Entry()
box.add(secret)
box.add(normal)
win.add(box)
win.show_all()
secret.grab_focus()
def ready():
    print("password" if secret.has_focus() else "error")
def report():
    print(normal.get_text() or "empty")
def paste():
    normal.paste_clipboard()
    GLib.timeout_add(135, report)
def typed():
    normal.set_text("NEW")
    normal.set_position(-1)
def peek(immediate):
    val=Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD).wait_for_text()
    print("prefetched" if val=="NEW" else "error")
    if immediate:
        typed()
def command(*args):
    cmd=sys.stdin.readline().strip()
    if not cmd:
        Gtk.main_quit()
        return False
    if cmd=="switch":
        print("private" if not secret.get_text() else "error")
        normal.grab_focus()
        return True
    normal.set_text("")
    if cmd in ("peek","overlap","inline","expired"):
        GLib.timeout_add(20,peek,cmd=="inline")
    if cmd in ("same","overlap","expired"):
        GLib.timeout_add(100,typed)
    GLib.timeout_add(1300 if cmd in ("unread","expired") else 10 if cmd=="fast" else 500,paste)
    return True
GLib.timeout_add(800,ready)
GLib.timeout_add(60000,Gtk.main_quit)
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
    std::thread::sleep(Duration::from_millis(1300));
    assert_eq!(focus::portal_snapshot(), Err(Reason::Secure));
    writeln!(input, "switch")?;
    assert_eq!(lines.next().unwrap()?, "private");
    std::thread::sleep(Duration::from_millis(200));
    lock_and_unlock()?;
    let mut clip = arboard::Clipboard::new()?;
    for i in 0..5 {
        for mode in [
            "slow", "observer", "same", "peek", "overlap", "inline", "expired", "unread", "fast",
        ] {
            // Exercise the two extra boundary cases once, keeping the full
            // five-round replay within the isolated display's 60 s timeout.
            if i != 0 && matches!(mode, "inline" | "expired") {
                continue;
            }
            let target = focus::portal_snapshot().unwrap();
            assert_eq!(focus::snapshot(), Ok(target));
            clip.set_text("OLD")?;
            std::thread::sleep(Duration::from_millis(120));
            let transfer = clipboard::Transfer::new(target.1);
            let receipt = focus::arm(target.0, "NEW", transfer.clone()).unwrap();
            let start = Instant::now();
            let result = clipboard::transaction(
                &transfer,
                "NEW",
                &|| focus::portal_snapshot() == Ok(target),
                || receipt.confirmed(),
                |guard| {
                    assert!(guard());
                    transfer.begin();
                    writeln!(input, "{mode}").unwrap();
                    if matches!(mode, "observer" | "unread") {
                        // This process is unrelated to the focused GTK process.
                        if std::env::var_os("DISPLAY").is_some() {
                            clipboard::x_observer_denied().unwrap();
                        } else {
                            assert!(!clip.get_text().is_ok_and(|s| s == "NEW"));
                        }
                        assert!(!transfer.target_read());
                    }
                    Ok(())
                },
            );
            assert!(transfer.started(), "GTK {i} {mode} rejected {result:?}");
            let elapsed = start.elapsed();
            let prefetched = matches!(mode, "peek" | "overlap" | "inline" | "expired");
            if prefetched {
                assert_eq!(lines.next().unwrap()?, "prefetched");
            }
            let got = lines.next().unwrap()?;
            eprintln!("GTK {i} {mode} {result:?} received={got} elapsed={elapsed:?}");
            if prefetched {
                assert!(elapsed >= Duration::from_millis(500));
                assert_eq!(
                    got,
                    if matches!(mode, "overlap" | "inline") {
                        "NEWNEW"
                    } else {
                        "NEW"
                    }
                );
                assert_eq!(result, Err(Reason::Unverified));
                assert!(!clip.get_text().is_ok_and(|s| s == "OLD" || s == "NEW"));
            } else if mode == "unread" {
                assert_eq!(got, "empty");
                assert_eq!(result, Err(Reason::Partial));
                assert!(!clip.get_text().is_ok_and(|s| s == "OLD" || s == "NEW"));
            } else {
                assert_eq!(got, if mode == "same" { "NEWNEW" } else { "NEW" });
                assert_eq!(result, Ok(()));
                assert_eq!(clip.get_text()?, "OLD");
            }
        }
    }
    writeln!(input)?;
    ensure!(gtk.wait()?.success(), "GTK 退出异常");
    Ok(())
}

#[test]
#[ignore = "requires focused Kate, GNOME Text Editor or Firefox on nested KWin inside private Xvfb"]
fn isolated_editor_readback() -> Result<()> {
    assert_eq!(
        std::env::var("WAYLAND_DISPLAY").unwrap(),
        "voice2text-editor-test"
    );
    let app = std::env::var("VOICE2TEXT_TEST_EDITOR")?;
    let bridge = app == "gnome-bridge";
    assert_eq!(std::env::var_os("DISPLAY").is_some(), bridge);
    // Only inject into the dedicated nested compositor, never the desktop.
    let (c, _) = x11rb::connect(Some(&std::env::var("VOICE2TEXT_TEST_XVFB")?))?;
    let xid = u32::from_str_radix(
        std::env::var("VOICE2TEXT_TEST_KWIN_XID")?.trim_start_matches("0x"),
        16,
    )?;
    c.set_input_focus(InputFocus::PARENT, xid, 0u32)?.check()?;
    let ctrl = code(&c, 0xffe3)?;
    let key = |sym| -> Result<()> {
        let k = code(&c, sym)?;
        for kind in [KEY_PRESS_EVENT, KEY_RELEASE_EVENT] {
            xtest::fake_input(&c, kind, k, 0, 0, 0, 0, 0)?.check()?;
        }
        std::thread::sleep(Duration::from_millis(120));
        Ok(())
    };
    let hotkey = |sym: u8| -> Result<()> {
        let k = code(&c, sym.into())?;
        for (kind, b) in [
            (KEY_PRESS_EVENT, ctrl),
            (KEY_PRESS_EVENT, k),
            (KEY_RELEASE_EVENT, k),
            (KEY_RELEASE_EVENT, ctrl),
        ] {
            xtest::fake_input(&c, kind, b, 0, 0, 0, 0, 0)?.check()?;
        }
        Ok(())
    };
    let mut clip = arboard::Clipboard::new()?;
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?;
    let _guard = runtime.enter();
    init_settings();
    std::thread::sleep(Duration::from_millis(1200));
    eprintln!(
        "ACCESS {:?} writable={}",
        accessibility::status(),
        accessibility::writable()
    );
    // Negative fixtures use the same focused browser and isolated seat.
    // Require the expected *stage* of rejection, not just any error.
    let mut reject = std::env::var("VOICE2TEXT_TEST_REJECT").ok();
    if reject.as_deref() == Some("no-widget") {
        assert!(matches!(
            focus::portal_snapshot(),
            Err(Reason::Unknown | Reason::Secure)
        ));
        assert!(matches!(
            focus::snapshot(),
            Err(Reason::Unknown | Reason::Secure)
        ));
        eprintln!("REJECT no-widget before dispatch");
        if std::env::var_os("VOICE2TEXT_TEST_ENABLE").is_some() {
            // Only in a private dbus-run-session with a disposable settings directory.
            let dir = std::env::var("XDG_RUNTIME_DIR")?;
            assert!(dir.starts_with("/tmp/"));
            assert_eq!(std::env::var("XDG_CONFIG_HOME")?, format!("{dir}/config"));
            assert!(std::env::var("DBUS_SESSION_BUS_ADDRESS")?.starts_with("unix:path=/tmp/dbus-"));
            assert_eq!(accessibility::status(), accessibility::Status::Disabled);
            assert!(!accessibility::writable());
            accessibility::enable();
            let until = Instant::now() + Duration::from_secs(4);
            while accessibility::status() != accessibility::Status::Enabled {
                assert!(Instant::now() < until, "{:?}", accessibility::status());
                std::thread::sleep(Duration::from_millis(30));
            }
            eprintln!("ACCESS enabled after explicit consent");
            std::thread::sleep(Duration::from_secs(3));
            // The private harness reopens the editor. Keep the same listener
            // and grant state, just like the resident application.
            let until = Instant::now() + Duration::from_secs(12);
            while !accessibility::writable() {
                assert!(
                    Instant::now() < until,
                    "editor did not report a text widget"
                );
                std::thread::sleep(Duration::from_millis(50));
            }
            reject = None;
        } else {
            return Ok(());
        }
    }
    let read_all = || -> Result<()> {
        hotkey(b'a')?;
        std::thread::sleep(Duration::from_millis(80));
        hotkey(b'c')?;
        std::thread::sleep(Duration::from_millis(175));
        Ok(())
    };
    if reject.as_deref() == Some("selection") {
        for _ in 0..3 {
            key(b'x'.into())?;
        }
        read_all()?;
        assert_eq!(clip.get_text()?, "xxx");
    }
    let mut document = String::new();
    for i in 0..5 {
        let f = focus::portal_snapshot().unwrap();
        let strict = focus::snapshot().map(|_| ());
        assert!(accessibility::writable());
        let text = if i == 0 {
            "岭南学院的同学正在用 Qwen3-ASR 和 Silero VAD 测试语音输入。".to_owned()
        } else {
            format!("审校A{i}终")
        };
        clip.set_text("OLD")?;
        let tr = clipboard::Transfer::new(f.1);
        let receipt = focus::arm(f.0, &text, tr.clone()).unwrap();
        let valid = || focus::portal_snapshot() == Ok(f);
        let send = |guard: &dyn Fn() -> bool| {
            assert!(guard());
            tr.begin();
            hotkey(b'v').unwrap();
            Ok(())
        };
        let r = if bridge {
            clipboard::x_transaction(&tr, &text, &valid, || receipt.confirmed(), send, None)
        } else {
            clipboard::transaction(&tr, &text, &valid, || receipt.confirmed(), send)
        };
        if let Some(mode) = reject.as_deref() {
            match mode {
                "selection" => {
                    assert!(bridge && !tr.started() && !tr.target_read());
                    assert_eq!(r, Err(Reason::Unknown));
                    assert_eq!(clip.get_text()?, "OLD");
                    read_all()?;
                    assert_eq!(clip.get_text()?, "xxx");
                    // Undo the user's original typing, collapse any selection
                    // and type a sentinel. A lost undo stack yields xxxx.
                    hotkey(b'z')?;
                    std::thread::sleep(Duration::from_millis(190));
                    key(0xff53)?;
                    key(b'x'.into())?;
                    read_all()?;
                    assert_eq!(clip.get_text()?, "x");
                }
                "opaque" => {
                    assert!(bridge && !tr.started() && !tr.target_read());
                    assert_eq!(r, Err(Reason::Unknown));
                    // Leave time for the independent observer on the private seat.
                    std::thread::sleep(Duration::from_millis(850));
                    assert_eq!(clip.get_text()?, "OLD");
                }
                "observer" | "conflict" => {
                    assert!(!bridge && tr.started());
                    assert_eq!(tr.target_read(), mode == "conflict");
                    assert_eq!(
                        r,
                        Err(if mode == "conflict" {
                            Reason::Unverified
                        } else {
                            Reason::Partial
                        })
                    );
                    assert!(!clip.get_text().is_ok_and(|s| s == "OLD" || s == text));
                }
                _ => panic!("unknown negative fixture"),
            }
            eprintln!("REJECT {mode} dispatched={} result={r:?}", tr.started());
            if std::env::var_os("VOICE2TEXT_TEST_RECOVER").is_some() {
                reject = None;
                continue;
            }
            return Ok(());
        }
        let stable = focus::portal_snapshot() == Ok(f);
        read_all()?;
        if bridge {
            document.push_str(&text);
            key(0xff53)?; // Right collapses the selection at the end.
        } else {
            document.clone_from(&text);
        }
        let exact = clip.get_text().is_ok_and(|s| s == document);
        eprintln!("REAL {app} {i} strict={strict:?} stable={stable} result={r:?} exact={exact}");
        assert!(exact && stable);
        assert_eq!(tr.target_read(), !bridge);
        assert_eq!(r, Ok(()));
    }
    Ok(())
}
