mod capsule;
mod card;
mod native;
pub mod settings;

use anyhow::Result;
pub use capsule::{Face, Tone};
use egui::Color32;
use lingnan_core::insertion::{Card, Reason};
use native::Panel;
use std::{
    path::PathBuf,
    time::{Duration, Instant},
};
use winit::{
    application::ApplicationHandler,
    event::WindowEvent,
    event_loop::{ActiveEventLoop, ControlFlow, EventLoop, EventLoopProxy},
    window::WindowId,
};

const HUD: Color32 = Color32::from_rgb(38, 39, 43);
const BLUE: Color32 = Color32::from_rgb(0, 112, 227);
const AMBER: Color32 = Color32::from_rgb(255, 177, 59);

pub enum Message {
    State(Face),
    Level(f32),
    Slot(String, bool),
    Card(Card),
    Review,
    Settings(bool),
    Demo,
    Exit,
}
pub struct Handle(EventLoopProxy<Message>);
impl Handle {
    pub fn send(&self, message: Message) {
        let _ = self.0.send_event(message);
    }
}
impl Drop for Handle {
    fn drop(&mut self) {
        self.send(Message::Exit)
    }
}

fn event_loop() -> Result<EventLoop<Message>> {
    let mut builder = EventLoop::with_user_event();
    #[cfg(unix)]
    {
        use winit::platform::x11::EventLoopBuilderExtX11;
        builder.with_any_thread(true);
        if has_x11() {
            builder.with_x11();
        }
    }
    #[cfg(windows)]
    {
        use winit::platform::windows::EventLoopBuilderExtWindows;
        builder.with_any_thread(true);
    }
    Ok(builder.build()?)
}
#[cfg(unix)]
fn has_x11() -> bool {
    std::env::var_os("DISPLAY").is_some_and(|s| !s.is_empty())
}

pub fn start(path: PathBuf) -> Option<Handle> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let result = event_loop().and_then(|el| {
            if tx.send(Handle(el.create_proxy())).is_err() {
                return Ok(());
            }
            App::run(path, el, false)
        });
        if let Err(e) = result {
            eprintln!("图形界面不可用，请使用托盘或终端 {e}");
        }
    });
    rx.recv().ok()
}

pub fn standalone(path: PathBuf, action: Message) -> Result<()> {
    let el = event_loop()?;
    el.create_proxy()
        .send_event(action)
        .map_err(|_| anyhow::anyhow!("无法启动图形界面"))?;
    App::run(path, el, true)
}

struct App {
    path: PathBuf,
    start: Instant,
    frame_at: Instant,
    standalone: bool,
    manual_only: bool,
    demo: Option<(u64, u64)>,
    capsule: capsule::Capsule,
    hud: Option<Panel>,
    view: card::View,
    card: Option<Panel>,
    editor: Option<(Panel, settings::Editor)>,
    error: Option<anyhow::Error>,
}
impl App {
    fn run(path: PathBuf, el: EventLoop<Message>, standalone: bool) -> Result<()> {
        // A regular xdg-toplevel has no non-activation or absolute positioning
        // contract. Keep recording on the tray until an explicit review there.
        #[cfg(unix)]
        let manual_only = !has_x11() && !standalone;
        #[cfg(windows)]
        let manual_only = false;
        let mut app = Self {
            path,
            start: Instant::now(),
            frame_at: Instant::now(),
            standalone,
            manual_only,
            demo: None,
            capsule: Default::default(),
            hud: None,
            view: Default::default(),
            card: None,
            editor: None,
            error: None,
        };
        el.run_app(&mut app)?;
        if let Some(e) = app.error {
            return Err(e);
        }
        Ok(())
    }
    fn now(&self) -> u64 {
        self.start.elapsed().as_millis() as u64
    }
    fn message(&mut self, el: &ActiveEventLoop, m: Message) -> Result<()> {
        let now = self.now();
        match m {
            Message::State(face) => {
                self.demo = None;
                self.capsule.set(face, now);
            }
            Message::Slot(label, ok) => self.capsule.notice(label, ok, now),
            Message::Level(level) => self.capsule.rms = level,
            Message::Card(item) => self.view.show(Some(item), now),
            Message::Review => {
                self.view.show(None, now);
                self.open_card(el)?;
            }
            Message::Settings(words) => {
                if let Some((panel, edit)) = &mut self.editor {
                    edit.words = words;
                    panel.window.focus_window();
                } else {
                    let edit = settings::Editor::open(self.path.clone(), words)?;
                    let panel =
                        Panel::new(el, "Voice2Text · 服务地址与 ASR 热词库", (556, 560), None)?;
                    self.editor = Some((panel, edit));
                }
            }
            Message::Demo => self.demo = Some((now, u64::MAX)),
            Message::Exit => el.exit(),
        }
        Ok(())
    }
    fn open_card(&mut self, el: &ActiveEventLoop) -> Result<()> {
        if !self.view.cards.batch.is_empty() && self.card.is_none() {
            self.card = Some(Panel::new(
                el,
                "Voice2Text · 没有插入的听写文字",
                (340, 210),
                Some(true),
            )?);
        }
        Ok(())
    }
    fn demo(&mut self, el: &ActiveEventLoop, now: u64) {
        let Some((start, last)) = self.demo else {
            return;
        };
        let t = now - start;
        let (stage, face) = match t {
            0..500 => (0, Face::Warming),
            500..4500 => {
                self.capsule.rms = 0.001 + 0.13 * (t as f32 / 357.).sin().powi(4);
                (
                    1 + t / 1000,
                    Face::Recording {
                        label: format!("0:0{} 原文", t / 1000),
                        busy: t > 3000,
                        warning: false,
                    },
                )
            }
            4500..6000 => (6, Face::Finishing(false)),
            6000..8000 => (7, Face::Terminal(Tone::Done, "已插入 12 字".into())),
            8000..10500 => (
                8,
                Face::Terminal(Tone::Partial, "已插入 0 字 · 1 段见右下角".into()),
            ),
            10500..11700 => (9, Face::Terminal(Tone::Cancel, "已取消".into())),
            11700..13200 => (10, Face::Terminal(Tone::Empty, "没识别到内容".into())),
            13200..16200 => (
                11,
                Face::Terminal(Tone::Error, "转写失败，没有插入内容".into()),
            ),
            _ => {
                self.demo = None;
                if self.standalone {
                    el.exit();
                }
                return;
            }
        };
        if stage != last {
            if stage == 8 && self.standalone {
                self.view.show(
                    Some(Card {
                        text: "岭南语音输入，今天我们一起测试专有名词和长句听写。".into(),
                        reason: Reason::Secure,
                        possible_prefix: false,
                    }),
                    now,
                );
            }
            self.capsule.set(face, now);
            self.demo = Some((start, stage));
        }
    }
    fn tick(&mut self, el: &ActiveEventLoop) -> Result<()> {
        let now = self.now();
        self.demo(el, now);
        self.capsule.tick(now);
        self.view.tick(now);
        if self.capsule.face == Face::Hidden || self.manual_only && self.demo.is_none() {
            self.hud = None;
        } else {
            let size = (self.capsule.width(now), 38);
            if let Some(panel) = &mut self.hud {
                panel.resize(size)?;
            } else {
                self.hud = Some(Panel::new(el, "Voice2Text · 听写", size, Some(false))?);
            }
        }
        if self.view.cards.batch.is_empty() {
            self.card = None;
        } else if !self.manual_only {
            self.open_card(el)?;
        }
        Ok(())
    }
    fn report(&mut self, el: &ActiveEventLoop, result: Result<()>) {
        if let Err(e) = result {
            eprintln!("图形界面错误 {e}");
            if self.standalone {
                self.error = Some(e);
                el.exit();
            } else {
                self.manual_only = true;
                self.demo = None;
                self.card = None;
                self.hud = None;
            }
        }
    }
    fn event(&mut self, el: &ActiveEventLoop, id: WindowId, event: WindowEvent) -> Result<()> {
        let now = self.now();
        if let Some(panel) = &mut self.hud
            && panel.window.id() == id
        {
            if matches!(event, WindowEvent::RedrawRequested) {
                panel.draw(|ui| self.capsule.draw(ui, now))?;
            }
        } else if let Some(panel) = &mut self.card
            && panel.window.id() == id
        {
            let _ = panel.input.on_window_event(&panel.window, &event);
            match event {
                WindowEvent::CursorEntered { .. } => self.view.hover = true,
                WindowEvent::CursorLeft { .. } => self.view.hover = false,
                WindowEvent::RedrawRequested => {
                    let mut h = 0;
                    panel.draw(|ui| h = self.view.draw(ui, now))?;
                    panel.resize((340, h.clamp(140, 310)))?;
                }
                WindowEvent::CloseRequested => self.view.cards.batch.clear(),
                _ => (),
            }
        } else if let Some((panel, edit)) = &mut self.editor
            && panel.window.id() == id
        {
            let response = panel.input.on_window_event(&panel.window, &event);
            let closing = matches!(event, WindowEvent::CloseRequested);
            let mut close = false;
            match event {
                WindowEvent::RedrawRequested => panel.draw(|ui| close = edit.draw(ui))?,
                WindowEvent::CloseRequested => {
                    edit.discard = edit.dirty();
                    close = !edit.discard;
                }
                _ => (),
            }
            if response.repaint || closing {
                panel.window.request_redraw();
            }
            if close {
                self.editor = None;
                if self.standalone {
                    el.exit();
                }
            }
        }
        Ok(())
    }
}
impl ApplicationHandler<Message> for App {
    fn resumed(&mut self, _: &ActiveEventLoop) {}
    fn user_event(&mut self, el: &ActiveEventLoop, m: Message) {
        let settings = matches!(m, Message::Settings(_));
        let result = self.message(el, m);
        // Invalid edits on disk should not disable live overlays.
        if settings && !self.standalone {
            if let Err(e) = result {
                eprintln!("无法打开听写设置 {e}");
            }
        } else {
            self.report(el, result);
        }
    }
    fn window_event(&mut self, el: &ActiveEventLoop, id: WindowId, event: WindowEvent) {
        let result = self.event(el, id, event);
        self.report(el, result);
    }
    fn about_to_wait(&mut self, el: &ActiveEventLoop) {
        let result = self.tick(el);
        self.report(el, result);
        let animated = self.hud.is_some() || self.card.is_some() || self.demo.is_some();
        if animated || self.editor.is_some() || !self.view.cards.batch.is_empty() {
            // Input and VAD events must not keep moving the frame deadline.
            let now = Instant::now();
            let cadence = Duration::from_millis(if animated { 33 } else { 250 });
            if now >= self.frame_at {
                for panel in [
                    self.hud.as_ref(),
                    self.card.as_ref(),
                    self.editor.as_ref().map(|p| &p.0),
                ]
                .into_iter()
                .flatten()
                {
                    panel.window.request_redraw();
                }
                self.frame_at = now + cadence;
            }
            self.frame_at = self.frame_at.min(now + cadence);
            el.set_control_flow(ControlFlow::WaitUntil(self.frame_at));
        } else {
            el.set_control_flow(ControlFlow::Wait);
        }
    }
}

#[test]
fn render_all_surfaces_without_a_display() {
    use egui_software_backend::{BufferMutRef, ColorFieldOrder, EguiSoftwareRender};
    let dir = tempfile::tempdir().unwrap();
    let mut editor = settings::Editor::open(dir.path().join("test.json"), false).unwrap();
    let ctx = egui::Context::default();
    let mut renderer = EguiSoftwareRender::new(ColorFieldOrder::Bgra);
    let mut view = card::View::default();
    for reason in [Reason::Elevated, Reason::Secure, Reason::Changed] {
        view.show(
            Some(Card {
                text: "听写正文".repeat(40),
                reason,
                possible_prefix: false,
            }),
            0,
        );
    }
    let mut state = capsule::Capsule::default();
    state.set(
        Face::Recording {
            label: "1:25 原文".into(),
            busy: true,
            warning: false,
        },
        0,
    );
    state.rms = 0.12;
    state.tick(100);
    for (page, width, height) in [(0, 556, 560), (1, 556, 560), (2, 340, 310), (3, 190, 38)] {
        let input = egui::RawInput {
            screen_rect: Some(egui::Rect::from_min_size(
                egui::Pos2::ZERO,
                egui::vec2(width as f32, height as f32),
            )),
            ..Default::default()
        };
        let mut output = ctx.run_ui(input, |ui| match page {
            0 | 1 => {
                editor.words = page == 1;
                assert!(!editor.draw(ui));
            }
            2 => {
                view.draw(ui, 100);
            }
            _ => state.draw(ui, 100),
        });
        let shapes = ctx.tessellate(output.shapes, output.pixels_per_point);
        let mut pixels = vec![[0; 4]; width * height];
        renderer.render(
            &mut BufferMutRef::new(&mut pixels, width, height),
            &shapes,
            &output.textures_delta,
            output.pixels_per_point,
        );
        output.textures_delta.clear();
        assert!(pixels.windows(2).any(|pair| pair[0] != pair[1]));
    }
    assert!(!editor.dirty());
    assert_eq!(view.cards.batch.len(), 3);
}
