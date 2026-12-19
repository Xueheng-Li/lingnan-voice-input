//! Optional smoke test. All windows, clipboard traffic and clicks stay on a fresh X server.
#![cfg(target_os = "linux")]
use anyhow::Result;
use std::{
    io::{BufRead, BufReader},
    process::{Child, Command, Stdio},
    thread::sleep,
    time::{Duration, Instant},
};
use x11rb::{
    connection::Connection,
    protocol::{shape, xproto::*, xtest},
};
struct Process(Child);
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn isolated_display() -> Result<(Process, String)> {
    let mut server = Process(
        Command::new("Xvfb")
            .args([
                "-displayfd",
                "1",
                "-nolisten",
                "tcp",
                "-screen",
                "0",
                "1280x800x24",
            ])
            .stdout(Stdio::piped())
            .spawn()?,
    );
    let mut number = String::new();
    BufReader::new(server.0.stdout.take().unwrap()).read_line(&mut number)?;
    let display = format!(":{}", number.trim().parse::<u32>()?);
    Ok((server, display))
}

#[test]
#[ignore = "requires Xvfb and X11 runtime libraries"]
fn menu_launch_without_tray_or_terminal_has_a_closeable_control_window() -> Result<()> {
    control_window(false)?;
    control_window(true)
}

fn control_window(stale: bool) -> Result<()> {
    let (_server, display) = isolated_display()?;
    let dir = tempfile::tempdir()?;
    let mut command = Command::new(env!("CARGO_BIN_EXE_lingnan-voice-desktop"));
    if stale {
        let path = dir.path().join("stale.json");
        std::fs::write(
            &path,
            r#"{"asrCredential":"abababab-1212-4123-8aaa-000000000000"}"#,
        )?;
        command.arg("--config").arg(path).env_remove("ASR_API_KEY");
    }
    let mut child = Process(
        command
            .env("DISPLAY", &display)
            .env("XDG_SESSION_TYPE", "x11")
            .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/missing")
            .env_remove("WAYLAND_DISPLAY")
            .env_remove("WAYLAND_SOCKET")
            .env_remove("AT_SPI_BUS_ADDRESS")
            .stdin(Stdio::null())
            .env("XDG_CONFIG_HOME", dir.path())
            .spawn()?,
    );
    let (c, screen) = x11rb::connect(Some(&display))?;
    let root = c.setup().roots[screen].root;
    let until = Instant::now() + Duration::from_secs(6);
    let win = loop {
        if let Some(w) = c
            .query_tree(root)?
            .reply()?
            .children
            .into_iter()
            .find(|&w| {
                c.get_window_attributes(w)
                    .ok()
                    .and_then(|r| r.reply().ok())
                    .is_some_and(|a| a.map_state == MapState::VIEWABLE)
            })
        {
            break w;
        }
        assert!(child.0.try_wait()?.is_none() && Instant::now() < until);
        sleep(Duration::from_millis(50));
    };
    let protocols = c.intern_atom(false, b"WM_PROTOCOLS")?.reply()?.atom;
    let close = c.intern_atom(false, b"WM_DELETE_WINDOW")?.reply()?.atom;
    c.send_event(
        false,
        win,
        EventMask::NO_EVENT,
        ClientMessageEvent::new(32, win, protocols, [close, 0, 0, 0, 0]),
    )?
    .check()?;
    loop {
        if let Some(status) = child.0.try_wait()? {
            assert!(status.success());
            return Ok(());
        }
        assert!(Instant::now() < until);
        sleep(Duration::from_millis(50));
    }
}

#[test]
#[ignore = "requires Xvfb and X11 runtime libraries"]
fn settings_idle_waits_for_events() -> Result<()> {
    let (_server, display) = isolated_display()?;
    let dir = tempfile::tempdir()?;
    let mut editor = Process(
        Command::new(env!("CARGO_BIN_EXE_lingnan-voice-desktop"))
            .env("DISPLAY", &display)
            .env_remove("WAYLAND_DISPLAY")
            .env_remove("WAYLAND_SOCKET")
            .arg("--settings")
            .arg("--config")
            .arg(dir.path().join("settings.json"))
            .spawn()?,
    );
    let cpu = || -> Result<u64> {
        let stat = std::fs::read_to_string(format!("/proc/{}/stat", editor.0.id()))?;
        let fields: Vec<_> = stat
            .rsplit_once(')')
            .unwrap()
            .1
            .split_whitespace()
            .collect();
        Ok(fields[11].parse::<u64>()? + fields[12].parse::<u64>()?)
    };
    sleep(Duration::from_secs(1));
    let (x, screen) = x11rb::connect(Some(&display))?;
    let root = x.setup().roots[screen].root;
    assert!(
        x.query_tree(root)?.reply()?.children.into_iter().any(|id| {
            x.get_window_attributes(id)
                .ok()
                .and_then(|r| r.reply().ok())
                .is_some_and(|a| a.map_state == MapState::VIEWABLE)
        }),
        "settings window never appeared"
    );
    let before = cpu()?;
    sleep(Duration::from_secs(4));
    let ticks = cpu()? - before;
    let hz = String::from_utf8(Command::new("getconf").arg("CLK_TCK").output()?.stdout)?
        .trim()
        .parse::<u64>()?;
    assert!(editor.0.try_wait()?.is_none());
    eprintln!("settings idle CPU: {ticks} ticks over 4 seconds ({hz} Hz)");
    assert!(ticks * 10 < 4 * hz, "idle editor kept repainting");
    Ok(())
}

#[test]
#[ignore = "requires Xvfb and X11 runtime libraries"]
fn overlay_focus_and_copy() -> Result<()> {
    check_overlay(1.)?;
    check_overlay(1.5)
}

fn check_overlay(scale: f64) -> Result<()> {
    let px = |n: i16| (f64::from(n) * scale).round() as i16;
    let (_server, display) = isolated_display()?;
    let (x, screen) = x11rb::connect(Some(&display))?;
    let root = x.setup().roots[screen].root;
    let sentinel = x.generate_id()?;
    x.create_window(
        0,
        sentinel,
        root,
        0,
        0,
        40,
        40,
        0,
        WindowClass::INPUT_OUTPUT,
        0,
        &CreateWindowAux::default(),
    )?
    .check()?;
    x.map_window(sentinel)?.check()?;
    x.set_input_focus(InputFocus::PARENT, sentinel, 0u32)?
        .check()?;
    let clipboard = x.intern_atom(false, b"CLIPBOARD")?.reply()?.atom;
    let mut demo = Process(
        Command::new(env!("CARGO_BIN_EXE_lingnan-voice-desktop"))
            .env("DISPLAY", &display)
            .env("WINIT_X11_SCALE_FACTOR", scale.to_string())
            .env_remove("WAYLAND_DISPLAY")
            .env_remove("WAYLAND_SOCKET")
            .env_remove("XDG_SESSION_TYPE")
            .arg("--gui-demo")
            .spawn()?,
    );
    let start = Instant::now();
    let mut recording = false;
    let (cx, cy) = 'card: loop {
        assert!(
            start.elapsed() < Duration::from_secs(20) && demo.0.try_wait()?.is_none(),
            "card missing"
        );
        assert_eq!(x.get_input_focus()?.reply()?.focus, sentinel);
        assert_eq!(x.get_selection_owner(clipboard)?.reply()?.owner, 0);
        for id in x.query_tree(root)?.reply()?.children {
            let Ok(attr) = x.get_window_attributes(id)?.reply() else {
                continue;
            };
            if attr.map_state != MapState::VIEWABLE || !attr.override_redirect {
                continue;
            }
            let g = x.get_geometry(id)?.reply()?;
            // A resize can be observed before its corresponding Shape update.
            let region = shape::query_extents(&x, id)?.reply()?;
            if !region.bounding_shaped
                || region.bounding_shape_extents_width != g.width
                || region.bounding_shape_extents_height != g.height
            {
                continue;
            }
            if g.height as i16 == px(38)
                && g.width as i16 == px(190)
                && g.x == (1280 - px(190)) / 2
                && g.y == 800 - px(82)
            {
                recording = true;
            }
            let bottom = 800 - px(16);
            if g.width as i16 == px(340)
                && g.x == 1280 - px(356)
                && g.height as i16 != px(210)
                && g.y + g.height as i16 == bottom
            {
                break 'card (g.x + px(90), bottom - px(37));
            }
        }
        sleep(Duration::from_millis(100));
    };
    assert!(recording);
    for (kind, key) in [
        (MOTION_NOTIFY_EVENT, 0),
        (BUTTON_PRESS_EVENT, 1),
        (BUTTON_RELEASE_EVENT, 1),
    ] {
        xtest::fake_input(&x, kind, key, 0, root, cx, cy, 0)?.check()?;
        sleep(Duration::from_millis(120));
    }
    let clicked = Instant::now();
    while x.get_selection_owner(clipboard)?.reply()?.owner == 0 {
        assert!(
            clicked.elapsed() < Duration::from_secs(2),
            "copy did not claim clipboard"
        );
        sleep(Duration::from_millis(30));
    }
    assert_eq!(x.get_input_focus()?.reply()?.focus, sentinel);
    Ok(())
}
