use egui::{Align2, Color32, FontId, Rect, Ui, pos2, vec2};

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Tone {
    Done,
    Partial,
    Empty,
    Error,
    Cancel,
}
impl Tone {
    fn dwell(self) -> u64 {
        match self {
            Self::Done => 2000,
            Self::Partial => 2500,
            Self::Empty => 1500,
            Self::Error => 3000,
            Self::Cancel => 1200,
        }
    }
    fn color(self) -> Color32 {
        match self {
            Self::Done => Color32::from_rgb(54, 213, 120),
            Self::Partial => super::AMBER,
            Self::Error => Color32::from_rgb(255, 99, 95),
            _ => Color32::LIGHT_GRAY,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub enum Face {
    #[default]
    Hidden,
    Warming(bool),
    Recording {
        label: String,
        busy: bool,
        warning: bool,
    },
    Finishing(bool),
    Refining,
    MeetingProgress(String),
    Terminal(Tone, String),
}

#[derive(Default)]
pub struct Capsule {
    pub face: Face,
    since: u64,
    last_frame: u64,
    pub rms: f32,
    level: f32,
    slot: Option<(String, Tone, u64)>,
}

fn meter(level: f32, rms: f32, dt: f32) -> f32 {
    let target = ((20. * rms.max(1e-5).log10() + 55.) / 40.).clamp(0., 1.);
    let tau = if target > level { 0.045 } else { 0.140 };
    level + (target - level) * (1. - (-dt / tau).exp())
}

impl Capsule {
    pub fn set(&mut self, face: Face, now: u64) {
        if !matches!(face, Face::Recording { .. }) {
            self.slot = None;
            self.rms = 0.;
            self.level = 0.;
        }
        self.face = face;
        self.since = now;
    }
    pub fn notice(&mut self, label: String, ok: bool, now: u64) {
        self.slot = Some((
            label,
            if ok { Tone::Done } else { Tone::Partial },
            now + if ok { 1500 } else { 2000 },
        ));
    }
    pub fn tick(&mut self, now: u64) {
        if matches!(self.face,Face::Terminal(t,_) if now>=self.since+t.dwell()) {
            self.face = Face::Hidden;
        }
        if self.slot.as_ref().is_some_and(|s| now >= s.2) {
            self.slot = None;
        }
        if !matches!(&self.face, Face::Recording { label, .. } if label == "录音中断，正在恢复")
        {
            self.level = meter(self.level, self.rms, (now - self.last_frame) as f32 / 1000.);
        }
        self.last_frame = now;
    }
    fn label(&self, now: u64) -> (&str, Color32) {
        match &self.face {
            Face::Recording { label, warning, .. } => {
                if *warning {
                    (label, super::AMBER)
                } else if let Some((s, t, _)) = &self.slot {
                    (s, t.color())
                } else {
                    (label, Color32::WHITE)
                }
            }
            Face::Warming(escape) if now >= self.since + 250 => (
                if *escape {
                    "准备麦克风…（Esc 可取消）"
                } else {
                    "准备麦克风…"
                },
                Color32::LIGHT_GRAY,
            ),
            Face::MeetingProgress(label) => (label, Color32::WHITE),
            Face::Refining => ("AI 润色中…", Color32::WHITE),
            Face::Finishing(false) => ("识别中…", Color32::WHITE),
            Face::Finishing(true) => ("识别中…  备用", super::AMBER),
            Face::Terminal(t, label) => (label, t.color()),
            _ => ("", Color32::WHITE),
        }
    }
    pub fn width(&self, now: u64) -> u32 {
        let label = self.label(now).0;
        if label.is_empty() {
            return 76;
        }
        let text = label
            .chars()
            .map(|c| if c.is_ascii() { 8 } else { 14 })
            .sum::<u32>();
        if matches!(self.face, Face::Recording { .. }) {
            (text + 102).clamp(190, 420)
        } else {
            (text + 56).clamp(116, 420)
        }
    }
    pub fn draw(&self, ui: &mut Ui, now: u64) {
        let p = ui.painter();
        let r = ui.max_rect();
        let y = r.center().y;
        let time = now as f32 / 1000.;
        p.rect_filled(r, 0, super::HUD);
        if self.slot.is_none()
            && matches!(
                self.face,
                Face::Finishing(_)
                    | Face::Refining
                    | Face::MeetingProgress(_)
                    | Face::Recording {
                        busy: true,
                        warning: false,
                        ..
                    }
            )
        {
            let x = (time * 0.75).fract() * (r.width() + 80.) - 40.;
            for i in -32i32..32 {
                p.rect_filled(
                    Rect::from_min_size(pos2(x + i as f32, 0.), vec2(1., r.height())),
                    0,
                    Color32::from_white_alpha((32 - i.unsigned_abs()) as u8),
                );
            }
        }
        let (label, color) = self.label(now);
        let mut left = 14.;
        if matches!(self.face, Face::Recording { .. }) || label.is_empty() {
            let warm = label.is_empty();
            if warm {
                p.circle_stroke(pos2(17., y), 4., (1.5, Color32::GRAY));
            } else {
                let dot = if matches!(self.face, Face::Recording { warning: true, .. }) {
                    super::AMBER
                } else {
                    Color32::from_rgb(255, 69, 58)
                };
                p.circle_filled(pos2(18., y), 4. + 0.6 * (time * 4.).sin(), dot);
            }
            let env = [0.40, 0.58, 0.76, 0.90, 1., 0.90, 0.76, 0.58, 0.40];
            let bars = if warm { &env[..3] } else { &env[..] };
            for (i, e) in bars.iter().enumerate() {
                let wobble = 0.90 + 0.10 * (time * 12. + i as f32).sin();
                let h = 3. + 16. * self.level.powf(0.7) * e * wobble;
                p.rect_filled(
                    Rect::from_center_size(
                        pos2(if warm { 42. } else { 31. } + i as f32 * 5., y),
                        vec2(3., h),
                    ),
                    2,
                    Color32::from_gray(224),
                );
            }
            left = 81.;
        } else if let Face::Terminal(t, _) = &self.face {
            let icon = match t {
                Tone::Done => "✓",
                Tone::Empty => "?",
                Tone::Cancel => "×",
                _ => "!",
            };
            p.circle_stroke(pos2(21., y), 7., (1.4, color));
            p.text(
                pos2(21., y),
                Align2::CENTER_CENTER,
                icon,
                FontId::proportional(12.),
                color,
            );
            left = 36.;
        } else if matches!(
            self.face,
            Face::Finishing(_) | Face::Refining | Face::MeetingProgress(_)
        ) {
            p.circle_stroke(pos2(21., y), 6., (1.5, Color32::GRAY));
            p.circle_filled(
                pos2(21. + 6. * (time * 6.).cos(), y + 6. * (time * 6.).sin()),
                2.,
                Color32::WHITE,
            );
            left = 36.;
        }
        let size = ((r.width() - left - 10.)
            / label
                .chars()
                .map(|c| if c.is_ascii() { 0.56 } else { 1. })
                .sum::<f32>()
                .max(1.))
        .clamp(10., 13.);
        if matches!(self.face, Face::Recording { warning: false, .. })
            && self.slot.is_none()
            && let Some((clock, mode)) = label.trim_end_matches(" 备用").rsplit_once(' ')
        {
            let area = p.text(
                pos2(left, y),
                Align2::LEFT_CENTER,
                clock,
                FontId::proportional(14.),
                color,
            );
            let badge = pos2(area.right() + 30., y);
            p.rect_filled(
                Rect::from_center_size(badge, vec2(40., 21.)),
                10,
                Color32::from_gray(69),
            );
            p.text(
                badge,
                Align2::CENTER_CENTER,
                mode,
                FontId::proportional(11.),
                Color32::from_gray(230),
            );
            if label.ends_with(" 备用") {
                p.text(
                    pos2(badge.x + 40., y),
                    Align2::CENTER_CENTER,
                    "备用",
                    FontId::proportional(11.),
                    super::AMBER,
                );
            }
        } else {
            p.text(
                pos2((r.width() + left - 14.) / 2., y),
                Align2::CENTER_CENTER,
                label,
                FontId::proportional(size),
                color,
            );
        }
    }
}

#[test]
fn dwell_and_meter() {
    let mut c = Capsule::default();
    c.set(Face::Warming(true), 0);
    assert_eq!(c.width(249), 76);
    assert!(c.width(250) > 76);
    assert_eq!(c.label(250).0, "准备麦克风…（Esc 可取消）");
    c.set(Face::Warming(false), 0);
    assert_eq!(c.label(250).0, "准备麦克风…");
    c.set(Face::Terminal(Tone::Cancel, "已取消".into()), 500);
    c.tick(1699);
    assert_ne!(c.face, Face::Hidden);
    c.tick(1700);
    assert_eq!(c.face, Face::Hidden);
    assert!((meter(0., 1., 0.045) - 0.632).abs() < 0.001);
    assert!((meter(1., 0., 0.140) - 0.368).abs() < 0.001);
}
