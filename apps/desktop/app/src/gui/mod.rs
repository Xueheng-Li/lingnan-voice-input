use lingnan_platform::tray::Publisher;
mod capsule;
mod card;
mod fonts;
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

#[cfg(target_os = "linux")]
use lingnan_platform::desktop::{Event, Events, Lease, Surface};

#[cfg(target_os = "linux")]
struct Controls {
    panel: Panel,
    tx: Events,
    status: tokio::sync::watch::Receiver<String>,
    _lease: Lease,
    english: bool,
    state: lingnan_platform::tray::Updates,
}
#[cfg(target_os = "linux")]
impl Controls {
    fn event(&mut self, event: &WindowEvent) -> Result<()> {
        let Self {
            panel,
            tx,
            status,
            english,
            state,
            ..
        } = self;
        match event {
            WindowEvent::CloseRequested => tx.emit(Event::Quit),
            WindowEvent::RedrawRequested => {
                let active = tx.active().is_some();
                let label = if *english {
                    use lingnan_platform::tray::Meeting;
                    match state.borrow().meeting {
                        Meeting::Recording => "Recording meeting",
                        Meeting::Processing => "Processing meeting…",
                        Meeting::Idle if active => "Dictation active",
                        Meeting::Idle => "Ready",
                    }
                    .to_owned()
                } else {
                    status.borrow().clone()
                };
                panel.draw(|ui| {
                    egui::CentralPanel::default().show(ui, |ui| {
                        ui.heading("Voice2Text");
                        ui.label(&label);
                        ui.separator();
                        let state = state.borrow_and_update().clone();
                        let meeting = state.meeting.action(active);
                        let mut polish = state.polish;
                        if ui
                            .add_enabled(
                                !active && state.llm_configured,
                                egui::Checkbox::new(
                                    &mut polish,
                                    if !*english {
                                        state.polish_label()
                                    } else if state.llm_restart_required {
                                        "AI polish (restart required)"
                                    } else {
                                        "AI polish"
                                    },
                                ),
                            )
                            .changed()
                        {
                            tx.emit(Event::Configure(lingnan_platform::tray::Change::Polish(
                                polish,
                            )));
                        }
                        ui.horizontal_wrapped(|ui| {
                            for (cn, en, action, enabled) in [
                                (
                                    if active {
                                        "停止听写"
                                    } else {
                                        "开始听写"
                                    },
                                    "Start / Stop",
                                    Event::Toggle,
                                    state.meeting == lingnan_platform::tray::Meeting::Idle,
                                ),
                                ("取消", "Cancel", Event::Cancel, active),
                                meeting,
                                (
                                    "打开会议记录文件夹",
                                    "Open meetings folder",
                                    Event::OpenMeetings,
                                    true,
                                ),
                                ("最近未插入的文字", "Review / Copy", Event::Review, true),
                                (
                                    "ASR 服务地址设置…",
                                    "Settings",
                                    Event::Settings(false),
                                    !active,
                                ),
                                (
                                    "编辑 ASR 热词库…",
                                    "Hotwords",
                                    Event::Settings(true),
                                    !active,
                                ),
                                (
                                    "编辑 AI 润色模板…",
                                    "Edit template",
                                    Event::Template,
                                    !active && state.llm_configured,
                                ),
                                ("LLM 设置…", "LLM settings", Event::LlmSettings, !active),
                                ("退出 Voice2Text", "Quit Voice2Text", Event::Quit, true),
                            ] {
                                if ui
                                    .add_enabled(
                                        enabled,
                                        egui::Button::new(if *english { en } else { cn }),
                                    )
                                    .clicked()
                                {
                                    tx.emit(action);
                                }
                            }
                        });
                    });
                })?;
            }
            _ => {
                if panel.input.on_window_event(&panel.window, event).repaint {
                    panel.window.request_redraw();
                }
            }
        }
        Ok(())
    }
}

pub enum Message {
    #[cfg(target_os = "linux")]
    Controls(Events, tokio::sync::watch::Receiver<String>),
    State(Face),
    Level(f32),
    Slot(String, bool),
    Card(Card, bool),
    Review,
    Settings(bool),
    HotkeySettings,
    LlmSettings,
    Template,
    Reload,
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

pub fn start(path: PathBuf, tray: Publisher) -> Option<Handle> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        struct Online(Publisher);
        impl Drop for Online {
            fn drop(&mut self) {
                self.0.send_modify(|s| s.gui = false);
            }
        }
        let result = event_loop().and_then(|el| {
            let _online = Online(tray.clone());
            tray.send_modify(|s| s.gui = true);
            if tx.send(Handle(el.create_proxy())).is_err() {
                return Ok(());
            }
            App::run(path, el, Some(tray))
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
    App::run(path, el, None)
}

struct App {
    path: PathBuf,
    start: Instant,
    frame_at: Instant,
    standalone: bool,
    manual_only: bool,
    demo: Option<(u64, u64)>,
    capsule: capsule::Capsule,
    #[cfg(target_os = "linux")]
    controls: Option<Controls>,
    hud: Option<Panel>,
    view: card::View,
    card: Option<Panel>,
    editors: Vec<(Panel, settings::Editor)>,
    tray: Option<Publisher>,
    error: Option<anyhow::Error>,
}
impl App {
    fn run(path: PathBuf, el: EventLoop<Message>, tray: Option<Publisher>) -> Result<()> {
        let standalone = tray.is_none();
        // A regular xdg-toplevel has no non-activation or absolute positioning
        // contract. Only show a recovery window after recording has ended.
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
            #[cfg(target_os = "linux")]
            controls: None,
            hud: None,
            view: Default::default(),
            card: None,
            editors: vec![],
            tray,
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
            #[cfg(target_os = "linux")]
            Message::Controls(tx, status) => {
                let mut panel = Panel::new(el, "Voice2Text · 听写控制", (430, 290), None)?;
                let english = panel.missing_font;
                // This window provides its own English fallback.
                panel.missing_font = false;
                self.controls = Some(Controls {
                    panel,
                    english,
                    status,
                    state: self.tray.as_ref().unwrap().subscribe(),
                    _lease: tx.attach(Surface::ControlWindow),
                    tx,
                });
            }
            Message::State(face) => {
                #[cfg(target_os = "linux")]
                if let Some(controls) = &self.controls {
                    controls.panel.window.request_redraw();
                }
                self.demo = None;
                self.capsule.set(face, now);
            }
            Message::Slot(label, ok) => self.capsule.notice(label, ok, now),
            Message::Level(level) => self.capsule.rms = level,
            Message::Card(item, copied) => {
                self.view.show(Some(item), now);
                self.view.auto_copied = copied;
                if self.manual_only {
                    self.open_card(el)?;
                }
            }
            Message::Review => {
                // Reopening recent history must never replace a longer visible batch.
                if self.view.cards.batch.len() <= self.view.cards.recent_count() {
                    self.view.show(None, now);
                }
                self.open_card(el)?;
            }
            Message::Reload => {
                #[cfg(target_os = "linux")]
                if let Some(controls) = &self.controls {
                    controls.panel.window.request_redraw();
                }
                for (panel, edit) in &mut self.editors {
                    edit.reload_if_clean()?;
                    panel.window.request_redraw();
                }
            }
            Message::Settings(_)
            | Message::HotkeySettings
            | Message::LlmSettings
            | Message::Template => {
                use settings::Page;
                let page = match m {
                    Message::Settings(true) => Page::Words,
                    Message::LlmSettings => Page::Llm,
                    Message::Template => Page::Template,
                    _ => Page::Asr,
                };
                let hotkey = matches!(m, Message::HotkeySettings);
                if let Some((panel, edit)) =
                    self.editors.iter_mut().find(|(_, edit)| edit.page == page)
                {
                    edit.reload_if_clean()?;
                    if hotkey {
                        edit.focus_hotkey = true;
                    }
                    panel.window.set_minimized(false);
                    panel.window.focus_window();
                    panel.window.request_redraw();
                } else {
                    let mut edit = settings::Editor::open(self.path.clone(), page)?;
                    edit.tray = self.tray.clone();
                    edit.focus_hotkey = hotkey;
                    let size = match page {
                        Page::Words => (500, 460),
                        Page::Llm => (520, 390),
                        Page::Template => (540, 480),
                        Page::Asr => (520, 500),
                    };
                    let panel = Panel::new(el, edit.title(), size, None)?;
                    self.editors.push((panel, edit));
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
                "Voice2Text · 听写卡片",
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
            0..500 => (0, Face::Warming(true)),
            500..4500 => {
                self.capsule.rms = 0.001 + 0.13 * (t as f32 / 357.).sin().powi(4);
                (
                    1 + t / 1000,
                    Face::Recording {
                        label: format!("0:0{} 标准", t / 1000),
                        busy: t > 3000,
                        warning: false,
                    },
                )
            }
            4500..6000 => (6, Face::Finishing(false)),
            6000..8000 => (7, Face::Terminal(Tone::Done, "已插入 12 字".into())),
            8000..10500 => (
                8,
                Face::Terminal(Tone::Partial, "已插入 0 字 · 1 段请查看听写卡片".into()),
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
                        scope: Default::default(),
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
        #[cfg(target_os = "linux")]
        if let Some(controls) = &mut self.controls
            && controls.panel.window.id() == id
        {
            return controls.event(&event);
        }
        if let Some(panel) = &mut self.hud
            && panel.window.id() == id
        {
            panel.overlay_event(&event)?;
            if matches!(event, WindowEvent::RedrawRequested) {
                panel.draw(|ui| self.capsule.draw(ui, now))?;
            }
        } else if let Some(panel) = &mut self.card
            && panel.window.id() == id
        {
            panel.overlay_event(&event)?;
            match event {
                WindowEvent::CursorEntered { .. } => self.view.hover = true,
                WindowEvent::CursorLeft { .. } => self.view.hover = false,
                WindowEvent::RedrawRequested => {
                    let mut h = 0;
                    let missing_font = panel.missing_font;
                    panel.draw(|ui| {
                        h = if missing_font {
                            self.view.font_help(ui, now)
                        } else {
                            self.view.draw(ui, now)
                        }
                    })?;
                    panel.resize((340, h.clamp(140, 310)))?;
                }
                WindowEvent::CloseRequested => self.view.cards.batch.clear(),
                _ => (),
            }
        } else if let Some(index) = self
            .editors
            .iter()
            .position(|(panel, _)| panel.window.id() == id)
        {
            let (panel, edit) = &mut self.editors[index];
            // egui-winit marks RedrawRequested itself as repaint=true.
            // Only forward non-paint events to avoid a self-sustaining loop.
            if !matches!(event, WindowEvent::RedrawRequested)
                && panel.input.on_window_event(&panel.window, &event).repaint
            {
                panel.window.request_redraw();
            }
            let mut close = false;
            match event {
                WindowEvent::RedrawRequested => panel.draw(|ui| close = edit.draw(ui))?,
                WindowEvent::Focused(true) => {
                    if let Err(e) = edit.reload_if_clean() {
                        eprintln!("无法重新读取设置 {e}");
                    }
                    panel.window.request_redraw();
                }
                WindowEvent::CloseRequested => {
                    edit.request_close();
                    close = !edit.discard;
                    if edit.discard {
                        panel.window.request_redraw();
                    }
                }
                _ => (),
            }
            if close {
                self.editors.remove(index);
                #[cfg(target_os = "linux")]
                if let Some(controls) = &self.controls {
                    controls.panel.window.request_redraw();
                }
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
        let settings = matches!(
            m,
            Message::Settings(_)
                | Message::HotkeySettings
                | Message::LlmSettings
                | Message::Template
                | Message::Reload
        );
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
        let now = Instant::now();
        let mut wake = None;
        if animated {
            let cadence = Duration::from_millis(33);
            if now >= self.frame_at {
                for panel in [self.hud.as_ref(), self.card.as_ref()]
                    .into_iter()
                    .flatten()
                {
                    panel.window.request_redraw();
                }
                self.frame_at = now + cadence;
            }
            wake = Some(self.frame_at);
        }
        for (panel, _) in &mut self.editors {
            let Some(deadline) = panel.repaint_at else {
                continue;
            };
            if deadline <= now {
                panel.repaint_at = None;
                panel.window.request_redraw();
            } else {
                wake = Some(wake.map_or(deadline, |t| t.min(deadline)));
            }
        }
        el.set_control_flow(wake.map_or(ControlFlow::Wait, ControlFlow::WaitUntil));
    }
}

#[test]
fn render_all_surfaces_without_a_display() {
    use egui_software_backend::{BufferMutRef, ColorFieldOrder, EguiSoftwareRender};
    let dir = tempfile::tempdir().unwrap();
    let mut editor =
        settings::Editor::open(dir.path().join("test.json"), settings::Page::Asr).unwrap();
    let ctx = egui::Context::default();
    let mut renderer = EguiSoftwareRender::new(ColorFieldOrder::Bgra);
    let mut view = card::View::default();
    for reason in [Reason::Elevated, Reason::Secure, Reason::Changed] {
        view.show(
            Some(Card {
                scope: Default::default(),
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
            label: "1:25 标准 备用".into(),
            busy: true,
            warning: false,
        },
        0,
    );
    state.rms = 0.12;
    state.tick(100);
    for (page, width, height) in [
        (0, 520, 500),
        (1, 500, 460),
        (2, 340, 310),
        (3, 190, 38),
        (4, 520, 390),
        (5, 540, 480),
    ] {
        let input = egui::RawInput {
            screen_rect: Some(egui::Rect::from_min_size(
                egui::Pos2::ZERO,
                egui::vec2(width as f32, height as f32),
            )),
            ..Default::default()
        };
        let mut output = ctx.run_ui(input, |ui| match page {
            0 | 1 | 4 | 5 => {
                use settings::Page;
                editor.page = match page {
                    1 => Page::Words,
                    4 => Page::Llm,
                    5 => Page::Template,
                    _ => Page::Asr,
                };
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
