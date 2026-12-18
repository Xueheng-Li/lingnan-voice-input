//! Windows are created hidden. Set all non-activation hints before the first map.
use anyhow::{Result, anyhow};
use egui_software_backend::{BufferMutRef, ColorFieldOrder, EguiSoftwareRender};
use std::{
    num::NonZeroU32,
    sync::{Arc, OnceLock},
};
use winit::{
    dpi::{LogicalSize, PhysicalPosition},
    event_loop::ActiveEventLoop,
    raw_window_handle::{HasWindowHandle, RawWindowHandle},
    window::{Window, WindowLevel},
};

fn fonts() -> egui::FontDefinitions {
    static FONTS: OnceLock<egui::FontDefinitions> = OnceLock::new();
    FONTS
        .get_or_init(|| {
            let mut defs = egui::FontDefinitions::default();
            #[cfg(unix)]
            let font = std::process::Command::new("/usr/bin/fc-match")
                .env_remove("ASR_API_KEY")
                .env_remove("ASR_FALLBACK_API_KEY")
                .args([
                    "-f",
                    "%{file}\\n%{index}",
                    "sans-serif:lang=zh-cn:charset=4e2d",
                ])
                .output()
                .ok()
                .and_then(|out| String::from_utf8(out.stdout).ok())
                .and_then(|s| {
                    let (path, index) = s.split_once('\n')?;
                    Some((std::fs::read(path).ok()?, index.parse().ok()?))
                })
                .or_else(|| {
                    std::fs::read("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc")
                        .ok()
                        .map(|d| (d, 2))
                });
            #[cfg(windows)]
            let font = std::env::var_os("SystemRoot").and_then(|root| {
                let dir = std::path::PathBuf::from(root).join("Fonts");
                ["msyh.ttc", "msyh.ttf", "simsun.ttc", "msjh.ttc"]
                    .iter()
                    .find_map(|p| std::fs::read(dir.join(p)).ok().map(|d| (d, 0)))
            });
            if let Some((data, index)) = font {
                defs.font_data.insert(
                    "Chinese".into(),
                    Arc::new(egui::FontData::from_blob(Arc::new(data), index)),
                );
                for names in defs.families.values_mut() {
                    names.push("Chinese".into());
                }
            } else {
                eprintln!("未找到中文字体，请安装思源黑体或微软雅黑");
            }
            defs
        })
        .clone()
}

pub struct Panel {
    pub window: Arc<Window>,
    pub input: egui_winit::State,
    renderer: EguiSoftwareRender,
    surface: softbuffer::Surface<Arc<Window>, Arc<Window>>,
    size: (u32, u32),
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
        let ctx = egui::Context::default();
        ctx.set_fonts(fonts());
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
            window,
            input,
            surface,
            renderer: EguiSoftwareRender::new(ColorFieldOrder::Bgra),
            size: (0, 0),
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
        if self.size == size {
            return Ok(());
        }
        let win = &self.window;
        let scale = win.scale_factor();
        let dim = LogicalSize::new(size.0, size.1);
        let (w, h): (u32, u32) = dim.to_physical::<u32>(scale).into();
        if self.size != (0, 0) {
            let _ = win.request_inner_size(dim);
        }
        self.size = size;
        if let Some(card) = self.overlay {
            let radius = if card { 14. } else { 19. };
            let mut area = win
                .current_monitor()
                .map(|m| {
                    let p = m.position();
                    (p.x, p.y, m.size().width as i32, m.size().height as i32)
                })
                .unwrap_or((0, 0, w as i32, h as i32));
            native_overlay(win, (w, h), (radius * scale).round() as i32, &mut area)?;
            let (x, y, width, height) = area;
            let left = if card {
                width - w as i32 - (20. * scale) as i32
            } else {
                (width - w as i32) / 2
            };
            let bottom = if card { 20. } else { 44. };
            win.set_outer_position(PhysicalPosition::new(
                x + left.max(0),
                y + (height - h as i32 - (bottom * scale) as i32).max(0),
            ));
        }
        Ok(())
    }
    pub fn draw(&mut self, paint: impl FnMut(&mut egui::Ui)) -> Result<()> {
        let size = self.window.inner_size();
        let (Some(w), Some(h)) = (NonZeroU32::new(size.width), NonZeroU32::new(size.height)) else {
            return Ok(());
        };
        self.surface.resize(w, h).map_err(|e| anyhow!("{e}"))?;
        let mut buf = self.surface.buffer_mut().map_err(|e| anyhow!("{e}"))?;
        let input = self.input.take_egui_input(&self.window);
        let ctx = self.input.egui_ctx().clone();
        let mut output = ctx.run_ui(input, paint);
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
#[cfg(windows)]
fn native_overlay(win: &Window, (w, h): (u32, u32), radius: i32, area: &mut Area) -> Result<()> {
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
        SetWindowPos(
            hwnd,
            HWND_TOPMOST,
            0,
            0,
            0,
            0,
            SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE | SWP_FRAMECHANGED,
        );
        let region = CreateRoundRectRgn(0, 0, w as i32 + 1, h as i32 + 1, 2 * radius, 2 * radius);
        if !region.is_null() && SetWindowRgn(hwnd, region, 1) == 0 {
            DeleteObject(region);
        }
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if GetMonitorInfoW(
            MonitorFromWindow(GetForegroundWindow(), MONITOR_DEFAULTTOPRIMARY),
            &mut info,
        ) != 0
        {
            let r = info.rcWork;
            *area = (r.left, r.top, r.right - r.left, r.bottom - r.top);
        }
    }
    Ok(())
}

#[cfg(unix)]
fn native_overlay(win: &Window, (w, h): (u32, u32), radius: i32, area: &mut Area) -> Result<()> {
    use x11rb::{
        connection::Connection,
        protocol::{shape, xproto::*},
    };
    let RawWindowHandle::Xlib(handle) = win.window_handle()?.as_raw() else {
        return Ok(());
    };
    let (conn, screen) = x11rb::connect(None)?;
    let root = conn.setup().roots[screen].root;
    if let Ok(pointer) = conn.query_pointer(root)?.reply() {
        let (x, y) = (pointer.root_x as i32, pointer.root_y as i32);
        for monitor in win.available_monitors() {
            let p = monitor.position();
            let (mw, mh) = (monitor.size().width as i32, monitor.size().height as i32);
            if (p.x..p.x + mw).contains(&x) && (p.y..p.y + mh).contains(&y) {
                *area = (p.x, p.y, mw, mh);
            }
        }
    }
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
