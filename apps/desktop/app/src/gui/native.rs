//! Windows are created hidden. Set all non-activation hints before the first map.
use anyhow::{Result, anyhow};
use egui_software_backend::{BufferMutRef, ColorFieldOrder, EguiSoftwareRender};
use std::{
    num::NonZeroU32,
    sync::Arc,
    time::{Duration, Instant},
};
use winit::{
    dpi::{LogicalSize, PhysicalPosition},
    event_loop::ActiveEventLoop,
    raw_window_handle::{HasWindowHandle, RawWindowHandle},
    window::{Window, WindowLevel},
};

// egui-winit publishes settled selections to PRIMARY. Keep card highlights
// local while preserving the user's explicit CopyText command.
pub(super) fn filter_card_output(output: &mut egui::PlatformOutput) {
    output
        .commands
        .retain(|cmd| !matches!(cmd, egui::OutputCommand::TextSelectionSettled(_)));
}

pub struct Panel {
    pub missing_font: bool,
    pub repaint_at: Option<Instant>,
    pub window: Arc<Window>,
    pub input: egui_winit::State,
    renderer: EguiSoftwareRender,
    surface: softbuffer::Surface<Arc<Window>, Arc<Window>>,
    size: (u32, u32),
    screen: Option<Screen>,
    next_probe: Instant,
    mask: Option<Mask>,
    overlay: Option<bool>,
}
impl Panel {
    pub fn new(
        el: &ActiveEventLoop,
        title: &str,
        size: (u32, u32),
        overlay: Option<bool>,
    ) -> Result<Self> {
        let dim = LogicalSize::new(size.0, size.1);
        let mut attr = Window::default_attributes()
            .with_title(title)
            .with_visible(false)
            .with_active(overlay.is_none())
            .with_inner_size(dim)
            .with_resizable(false);
        if overlay.is_none() {
            use lingnan_platform::tray::icon::Icon;
            if let Some((n, dib)) = Icon::Idle.frames().last() {
                attr = attr.with_window_icon(
                    winit::window::Icon::from_rgba(Icon::rgba(n, dib), n as u32, n as u32).ok(),
                );
            }
        }
        if overlay.is_some() {
            attr = attr
                .with_decorations(false)
                .with_window_level(WindowLevel::AlwaysOnTop);
            #[cfg(unix)]
            {
                use winit::platform::x11::WindowAttributesExtX11;
                attr = attr.with_override_redirect(true);
            }
            #[cfg(windows)]
            {
                use winit::platform::windows::WindowAttributesExtWindows;
                attr = attr.with_skip_taskbar(true);
            }
        }
        let window = Arc::new(el.create_window(attr)?);
        if overlay.is_none()
            && let Some(screen) = window.current_monitor()
        {
            let size = screen.size();
            let outer = window.outer_size();
            let mut pos = screen.position();
            pos.x += (size.width.saturating_sub(outer.width) / 2) as i32;
            pos.y += (size.height.saturating_sub(outer.height) / 2) as i32;
            window.set_outer_position(pos);
        }
        let ctx = egui::Context::default();
        let fonts = super::fonts::load();
        let missing_font = fonts.is_none();
        if let Some(fonts) = fonts {
            ctx.set_fonts(fonts);
        } else {
            eprintln!("{}", super::fonts::HELP);
        }
        ctx.set_visuals(
            if overlay.is_some() || window.theme() == Some(winit::window::Theme::Dark) {
                egui::Visuals::dark()
            } else {
                egui::Visuals::light()
            },
        );
        ctx.options_mut(|o| o.zoom_with_keyboard = false);
        let input = egui_winit::State::new(
            ctx,
            egui::ViewportId::ROOT,
            &window,
            Some(window.scale_factor() as f32),
            window.theme(),
            None,
        );
        let context = softbuffer::Context::new(window.clone()).map_err(|e| anyhow!("{e}"))?;
        let surface =
            softbuffer::Surface::new(&context, window.clone()).map_err(|e| anyhow!("{e}"))?;
        let mut panel = Self {
            missing_font,
            repaint_at: None,
            window,
            input,
            surface,
            renderer: EguiSoftwareRender::new(ColorFieldOrder::Bgra),
            size: (0, 0),
            screen: None,
            next_probe: Instant::now(),
            mask: None,
            overlay,
        };
        panel.resize(size)?;
        #[cfg(windows)]
        if overlay.is_some() {
            use windows_sys::Win32::UI::WindowsAndMessaging::{SW_SHOWNOACTIVATE, ShowWindow};
            // winit's set_visible rewrites GWL_EXSTYLE after ShowWindow.
            // Map the already configured overlay directly to retain NOACTIVATE.
            if let RawWindowHandle::Win32(handle) = panel.window.window_handle()?.as_raw() {
                // SAFETY: live HWND, owned by this event loop.
                unsafe {
                    ShowWindow(handle.hwnd.get() as _, SW_SHOWNOACTIVATE);
                }
            }
        } else {
            panel.window.set_visible(true);
        }
        #[cfg(unix)]
        panel.window.set_visible(true);
        panel.window.request_redraw();
        Ok(panel)
    }
    pub fn resize(&mut self, size: (u32, u32)) -> Result<()> {
        let Some(card) = self.overlay else {
            return Ok(());
        };
        let now = Instant::now();
        if self.size == size && now < self.next_probe {
            return Ok(());
        }
        let win = &self.window;
        let pinned = if card {
            self.screen.map(|s| s.id)
        } else {
            None
        };
        let target = target_screen(win, card, pinned)?;
        let force = self.mask.is_none();
        self.next_probe = now + Duration::from_millis(500);
        if !force && self.size == size && self.screen == Some(target) {
            return Ok(());
        }
        let layout = target.place(size, card);
        self.screen = Some(target);
        self.size = size;
        win.set_outer_position(layout.origin);
        let actual = if win.inner_size() != layout.size {
            win.request_inner_size(layout.size)
                .unwrap_or_else(|| win.inner_size())
        } else {
            win.inner_size()
        };
        self.set_mask(actual)
    }
    fn set_mask(&mut self, actual: winit::dpi::PhysicalSize<u32>) -> Result<()> {
        if let (Some(screen), Some(card)) = (self.screen, self.overlay)
            && actual.width > 0
            && actual.height > 0
        {
            let mask = screen.mask(actual, card);
            if self.mask != Some(mask) {
                native_overlay(&self.window, actual.into(), mask.radius)?;
                self.mask = Some(mask);
            }
        }
        Ok(())
    }
    pub fn overlay_event(&mut self, event: &winit::event::WindowEvent) -> Result<()> {
        use winit::event::WindowEvent;
        let _ = self.input.on_window_event(&self.window, event);
        match event {
            WindowEvent::ScaleFactorChanged { .. } => {
                self.mask = None;
                self.size = (0, 0);
                self.next_probe = Instant::now();
                self.window.request_redraw();
            }
            WindowEvent::Resized(physical) => {
                // X11 and WM_DPICHANGED can complete after request_inner_size.
                self.set_mask(*physical)?;
                self.window.request_redraw();
            }
            _ => (),
        }
        Ok(())
    }
    pub fn draw(&mut self, mut paint: impl FnMut(&mut egui::Ui)) -> Result<()> {
        let size = self.window.inner_size();
        let (Some(w), Some(h)) = (NonZeroU32::new(size.width), NonZeroU32::new(size.height)) else {
            return Ok(());
        };
        self.set_mask(size)?;
        self.surface.resize(w, h).map_err(|e| anyhow!("{e}"))?;
        let mut buf = self.surface.buffer_mut().map_err(|e| anyhow!("{e}"))?;
        let input = self.input.take_egui_input(&self.window);
        let ctx = self.input.egui_ctx().clone();
        let mut output = ctx.run_ui(input, |ui| {
            if self.missing_font && self.overlay != Some(true) {
                egui::CentralPanel::default().show(ui, |ui| {
                    ui.label(if self.overlay == Some(false) {
                        "Install CJK font"
                    } else {
                        super::fonts::HELP
                    });
                });
            } else {
                paint(ui);
            }
        });
        self.repaint_at = output
            .viewport_output
            .get(&egui::ViewportId::ROOT)
            .and_then(|v| Instant::now().checked_add(v.repaint_delay));
        if self.overlay == Some(true) {
            filter_card_output(&mut output.platform_output);
        }
        self.input
            .handle_platform_output(&self.window, output.platform_output);
        let shapes = ctx.tessellate(output.shapes, output.pixels_per_point);
        self.renderer.render(
            &mut BufferMutRef::new(
                bytemuck::cast_slice_mut(&mut buf),
                size.width as usize,
                size.height as usize,
            ),
            &shapes,
            &output.textures_delta,
            output.pixels_per_point,
        );
        output.textures_delta.clear();
        self.window.pre_present_notify();
        buf.present().map_err(|e| anyhow!("{e}"))
    }
}

type Area = (i32, i32, i32, i32);
use winit::dpi::PhysicalSize;
#[derive(Clone, Copy, Debug, PartialEq)]
struct Screen {
    id: usize,
    work: Area,
    scale: f64,
}
#[derive(Clone, Copy, Debug, PartialEq)]
struct Mask {
    actual: PhysicalSize<u32>,
    radius: i32,
}
#[derive(Debug, PartialEq)]
struct Placement {
    size: PhysicalSize<u32>,
    origin: PhysicalPosition<i32>,
}
impl Screen {
    fn place(self, (w, h): (u32, u32), card: bool) -> Placement {
        let size: PhysicalSize<u32> = LogicalSize::new(w, h).to_physical(self.scale);
        let (x, y, width, height) = self.work;
        let margin = ((if card { 16. } else { 44. }) * self.scale).round() as i32;
        let left = if card {
            width - size.width as i32 - margin
        } else {
            (width - size.width as i32) / 2
        };
        Placement {
            size,
            origin: PhysicalPosition::new(
                x + left.max(0),
                y + (height - size.height as i32 - margin).max(0),
            ),
        }
    }
    fn mask(self, actual: PhysicalSize<u32>, card: bool) -> Mask {
        let radius = ((if card { 14. } else { 19. }) * self.scale).round() as i32;
        Mask {
            actual,
            radius: radius.min((actual.width.min(actual.height) / 2) as i32),
        }
    }
}
fn choose(screens: &[Screen], pinned: Option<usize>, preferred: usize) -> Option<Screen> {
    screens
        .iter()
        .find(|s| Some(s.id) == pinned)
        .or_else(|| screens.iter().find(|s| s.id == preferred))
        .or_else(|| screens.first())
        .copied()
}

#[cfg(windows)]
fn target_screen(win: &Window, card: bool, pinned: Option<usize>) -> Result<Screen> {
    use windows_sys::Win32::{Foundation::POINT, Graphics::Gdi::*, UI::WindowsAndMessaging::*};
    use winit::platform::windows::MonitorHandleExtWindows;
    // SAFETY: monitor handles come from this desktop; failed queries during
    // hot unplug are skipped. No borrowed native pointers escape.
    unsafe {
        let mut cursor = POINT::default();
        let monitor = if card && GetCursorPos(&mut cursor) != 0 {
            MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST)
        } else {
            MonitorFromWindow(GetForegroundWindow(), MONITOR_DEFAULTTOPRIMARY)
        };
        let screens: Vec<_> = win
            .available_monitors()
            .filter_map(|m| {
                let mut info = MONITORINFO {
                    cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                    ..Default::default()
                };
                let id = m.hmonitor() as usize;
                if GetMonitorInfoW(id as _, &mut info) == 0 {
                    return None;
                }
                let r = info.rcWork;
                Some(Screen {
                    id,
                    work: (r.left, r.top, r.right - r.left, r.bottom - r.top),
                    scale: m.scale_factor(),
                })
            })
            .collect();
        choose(&screens, pinned, monitor as usize).ok_or_else(|| anyhow!("没有可用显示器"))
    }
}
#[cfg(windows)]
fn native_overlay(win: &Window, (w, h): (u32, u32), radius: i32) -> Result<()> {
    use windows_sys::Win32::{Graphics::Gdi::*, UI::WindowsAndMessaging::*};
    let RawWindowHandle::Win32(handle) = win.window_handle()?.as_raw() else {
        return Err(anyhow!("缺少 HWND"));
    };
    let hwnd = handle.hwnd.get() as _;
    // SAFETY: live HWND on its owning thread. The system takes ownership
    // of the region on success. Never issue an activating show or move.
    unsafe {
        let flags = GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32
            | WS_EX_NOACTIVATE
            | WS_EX_TOOLWINDOW
            | WS_EX_TOPMOST;
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, flags as isize);
        anyhow::ensure!(
            GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32 & WS_EX_NOACTIVATE != 0,
            "无法禁用窗口激活"
        );
        anyhow::ensure!(
            SetWindowPos(
                hwnd,
                HWND_TOPMOST,
                0,
                0,
                0,
                0,
                SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE | SWP_FRAMECHANGED,
            ) != 0
                && GetWindowLongPtrW(hwnd, GWL_EXSTYLE) as u32 & WS_EX_TOPMOST != 0,
            "无法置顶浮窗"
        );
        let region = CreateRoundRectRgn(0, 0, w as i32 + 1, h as i32 + 1, 2 * radius, 2 * radius);
        anyhow::ensure!(!region.is_null(), "无法创建浮窗区域");
        if SetWindowRgn(hwnd, region, 1) == 0 {
            DeleteObject(region);
            return Err(anyhow!("无法更新浮窗区域"));
        }
    }
    Ok(())
}

#[cfg(unix)]
fn target_screen(win: &Window, _card: bool, pinned: Option<usize>) -> Result<Screen> {
    use winit::platform::x11::MonitorHandleExtX11;
    use x11rb::{
        connection::Connection,
        protocol::xproto::{AtomEnum, ConnectionExt},
    };
    if !matches!(win.window_handle()?.as_raw(), RawWindowHandle::Xlib(_)) {
        // Native Wayland positions toplevels itself.
        return Ok(Screen {
            id: 0,
            work: (0, 0, 0, 0),
            scale: win.scale_factor(),
        });
    }
    let (conn, screen) = x11rb::connect(None)?;
    let root = conn.setup().roots[screen].root;
    let pointer = conn.query_pointer(root)?.reply().ok();
    let screens: Vec<_> = win
        .available_monitors()
        .map(|m| {
            let p = m.position();
            Screen {
                id: m.native_id() as usize,
                work: (p.x, p.y, m.size().width as i32, m.size().height as i32),
                scale: m.scale_factor(),
            }
        })
        .collect();
    let preferred = screens
        .iter()
        .find(|s| {
            let (x, y, w, h) = s.work;
            pointer.as_ref().is_some_and(|p| {
                (x..x + w).contains(&(p.root_x as i32)) && (y..y + h).contains(&(p.root_y as i32))
            })
        })
        .map_or(0, |s| s.id);
    let mut target =
        choose(&screens, pinned, preferred).ok_or_else(|| anyhow!("没有可用显示器"))?;
    let area = &mut target.work;
    // Intersect the selected monitor with the current desktop's EWMH
    // work area when provided (panels can occupy the bottom edge).
    let property = |name: &[u8]| -> Option<Vec<u32>> {
        let atom = conn.intern_atom(true, name).ok()?.reply().ok()?.atom;
        if atom == 0 {
            return None;
        }
        let reply = conn
            .get_property(false, root, atom, AtomEnum::CARDINAL, 0, 4096)
            .ok()?
            .reply()
            .ok()?;
        Some(reply.value32()?.collect())
    };
    let desktop = property(b"_NET_CURRENT_DESKTOP")
        .and_then(|v| v.first().copied())
        .unwrap_or(0) as usize;
    if let Some(work) = property(b"_NET_WORKAREA")
        && let Some(&[x, y, w, h]) = work.as_chunks::<4>().0.get(desktop)
    {
        let left = area.0.max(x as i32);
        let top = area.1.max(y as i32);
        let right = (area.0 + area.2).min((x as i32).saturating_add(w as i32));
        let bottom = (area.1 + area.3).min((y as i32).saturating_add(h as i32));
        if right > left && bottom > top {
            *area = (left, top, right - left, bottom - top);
        }
    }
    Ok(target)
}

#[cfg(unix)]
fn native_overlay(win: &Window, (w, h): (u32, u32), radius: i32) -> Result<()> {
    use x11rb::protocol::{shape, xproto::*};
    let RawWindowHandle::Xlib(handle) = win.window_handle()?.as_raw() else {
        return Ok(());
    };
    let (conn, _) = x11rb::connect(None)?;
    let id = handle.window as u32;
    // Round the real bounding and input region even on a non-composited desktop.
    let rows: Vec<_> = (0..h as i32)
        .map(|y| {
            let dy = (radius - y.min(h as i32 - y - 1)).max(0);
            let x = radius - ((radius * radius - dy * dy) as f32).sqrt().round() as i32;
            Rectangle {
                x: x as i16,
                y: y as i16,
                width: (w as i32 - 2 * x).max(1) as u16,
                height: 1,
            }
        })
        .collect();
    if let Ok(cookie) = shape::rectangles(
        &conn,
        shape::SO::SET,
        shape::SK::BOUNDING,
        ClipOrdering::Y_SORTED,
        id,
        0,
        0,
        &rows,
    ) {
        let _ = cookie.check();
    }
    Ok(())
}

#[test]
fn pinned_card_follows_dpi_and_work_area_not_cursor() {
    let low = Screen {
        id: 1,
        scale: 1.,
        work: (0, 0, 1280, 800),
    };
    let high = Screen {
        id: 2,
        scale: 1.5,
        work: (-1920, 0, 1920, 1200),
    };
    let screens = [low, high];
    let first = choose(&screens, None, 2).unwrap();
    assert_eq!(first, high);
    assert_eq!(
        first.place((340, 180), true),
        Placement {
            size: PhysicalSize::new(510, 270),
            origin: PhysicalPosition::new(-534, 906)
        }
    );
    let pinned = choose(&screens, Some(first.id), 1).unwrap();
    assert_eq!(
        pinned.place((340, 220), true).origin,
        PhysicalPosition::new(-534, 846)
    );
    let changed = Screen {
        scale: 2.,
        work: (-1920, 0, 1920, 1160),
        ..high
    };
    let updated = choose(&[low, changed], Some(first.id), 1).unwrap();
    assert_ne!(updated, pinned);
    assert_eq!(
        updated.place((340, 180), true).origin,
        PhysicalPosition::new(-712, 768)
    );
    assert_eq!(choose(&[low], Some(2), 1), Some(low));
    assert_eq!(
        high.place((190, 38), false).origin,
        PhysicalPosition::new(-1103, 1077)
    );
    let actual = PhysicalSize::new(284, 56);
    assert_eq!(high.mask(actual, false), Mask { actual, radius: 28 });
    assert_ne!(low.mask(actual, false), high.mask(actual, false));
}
