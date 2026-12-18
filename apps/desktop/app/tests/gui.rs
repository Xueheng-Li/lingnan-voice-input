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
    protocol::{xproto::*, xtest},
};
struct Process(Child);
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
#[ignore = "requires Xvfb and X11 runtime libraries"]
fn overlay_focus_and_copy() -> Result<()> {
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
            .env("WINIT_X11_SCALE_FACTOR", "1")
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
            if g.height == 38 && g.width == 190 && g.x == 545 && g.y == 718 {
                recording = true;
            }
            if g.width == 340 && g.x == 920 && g.height != 210 && g.y + g.height as i16 == 780 {
                break 'card (g.x + 90, 780 - 37);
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
