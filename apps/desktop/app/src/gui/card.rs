use super::{AMBER, BLUE, HUD};
use egui::{Button, Color32, Frame, Label, RichText, Ui, vec2};
use lingnan_core::insertion::{Card, Cards, Reason};
use lingnan_platform::desktop::Clipboard;

#[derive(Default)]
pub struct View {
    pub cards: Cards,
    pub hover: bool,
    pub auto_copied: bool,
    feedback: Option<(bool, u64)>,
    row_feedback: std::collections::HashMap<usize, (bool, u64)>,
    clipboard: Clipboard,
    generation: u64,
}
fn row_warning(item: &Card) -> Option<&'static str> {
    match (item.possible_prefix, item.reason) {
        (true, Reason::Incomplete) => Some("残稿 · 可能已输入部分文字，请核对"),
        (true, Reason::Secure | Reason::Unknown | Reason::Elevated) => {
            Some("仅手动复制 · 可能已输入部分文字，请核对")
        }
        (true, Reason::Unverified) => Some("应用已读取，可能已输入部分文字，请核对"),
        (true, _) => Some("可能已输入部分文字，请核对"),
        (false, Reason::Incomplete) => Some("残稿，请核对"),
        _ => None,
    }
}

fn header(batch: &[Card]) -> (String, String) {
    let n = batch.len();
    if n > 1 && batch.iter().any(|card| card.possible_prefix) {
        return (
            format!("{n} 段听写待核对"),
            "全部复制包含可能已输入的文字，请先核对，避免重复粘贴".into(),
        );
    }
    let item = batch.last().unwrap();
    if item.possible_prefix {
        let reason = match item.reason {
            Reason::Secure => "涉及安全输入，仅可手动复制",
            Reason::Incomplete => "转写不完整，请核对残稿",
            Reason::Elevated | Reason::Unknown => "安全状态不明，仅可手动复制",
            Reason::Unverified => "应用已读取文字，插入结果待核对",
            _ => "听写结果待核对",
        };
        return (reason.into(), "可能已有部分文字，请先核对再补齐".into());
    }
    let (title, detail) = match item.reason {
        Reason::Secure => ("当前输入框不适合自动输入", "请确认输入位置后再手动复制"),
        Reason::Changed => (
            "这段没有粘贴到当前窗口",
            "输入位置已改变，为免粘错位置，没有自动粘贴",
        ),
        Reason::Elevated => ("目标权限较高，没有粘贴", "请确认当前窗口后再手动复制"),
        #[cfg(target_os = "linux")]
        Reason::Unsupported => (
            "听写全文，未自动粘贴",
            "复制后按 Ctrl+V，终端通常使用 Ctrl+Shift+V",
        ),
        Reason::Incomplete => ("转写不完整，没有粘贴", "以下为残稿，请先核对内容"),
        _ => ("这段没有插入", item.message()),
    };
    if n > 1 {
        (format!("{n} 段没有插入"), format!("最近一段：{detail}"))
    } else {
        (title.into(), detail.into())
    }
}
fn copy_selection(cards: &Cards, index: Option<usize>, write: impl FnOnce(&str) -> bool) -> bool {
    match index {
        Some(i) => write(&cards.batch[i].text),
        None => write(&cards.combined()),
    }
}
impl View {
    pub fn show(&mut self, item: Option<Card>, now: u64) {
        self.auto_copied = false;
        self.feedback = None;
        self.row_feedback.clear();
        self.generation += 1;
        if let Some(item) = item {
            self.cards.add(item, now)
        } else {
            self.cards.reopen(now)
        }
    }
    pub fn tick(&mut self, now: u64) {
        self.cards.tick(now, self.hover);
        self.row_feedback.retain(|_, (_, until)| now < *until);
        if let Some((ok, until)) = self.feedback
            && now >= until
        {
            if ok {
                self.cards.batch.clear();
            }
            self.feedback = None;
        }
        if self.cards.batch.is_empty() {
            self.hover = false;
        }
    }
    fn label(&self, index: Option<usize>) -> &'static str {
        if let Some(i) = index
            && let Some((ok, _)) = self.row_feedback.get(&i)
        {
            return if *ok { "已复制" } else { "失败" };
        }
        if index.is_none()
            && let Some((ok, _)) = self.feedback
        {
            if ok {
                "已复制"
            } else {
                "复制失败，请重试"
            }
        } else if index.is_none() && self.cards.batch.len() > 1 {
            "全部复制"
        } else {
            "复制"
        }
    }
    fn copy(&mut self, index: Option<usize>, now: u64) {
        let ok = copy_selection(&self.cards, index, |text| {
            self.clipboard.write_explicit(text).is_ok()
        });
        if let Some(i) = index {
            self.row_feedback.insert(i, (ok, now + 1600));
        } else {
            self.feedback = Some((ok, now + 1600));
        }
    }

    // Keep explicit recovery available even if no CJK font is installed.
    // Never imply that the transcript has been previewed.
    pub fn font_help(&mut self, ui: &mut Ui, now: u64) -> u32 {
        ui.painter().rect_filled(ui.max_rect(), 0, HUD);
        Frame::NONE.inner_margin(14).show(ui, |ui| {
            ui.set_width(312.);
            ui.label(super::fonts::HELP);
            ui.label(format!(
                "Preview unavailable. This batch may contain private text ({} segments).",
                self.cards.batch.len()
            ));
            if self.cards.batch.iter().any(|c| c.possible_prefix) {
                ui.colored_label(
                    AMBER,
                    "Some text may already be inserted. Check before pasting.",
                );
            }
            ui.horizontal(|ui| {
                let label = match self.feedback {
                    Some((true, _)) => "Copied",
                    Some((false, _)) => "Copy failed. Retry",
                    None => "Copy entire batch",
                };
                if ui.button(label).clicked() {
                    self.copy(None, now);
                }
                if ui.button("Close").clicked() {
                    self.cards.batch.clear();
                }
            });
        });
        196
    }
    pub fn draw(&mut self, ui: &mut Ui, now: u64) -> u32 {
        let n = self.cards.batch.len();
        let Some(item) = self.cards.batch.last() else {
            return 160;
        };
        let (title, detail) = if n == 1 && self.auto_copied && !item.possible_prefix {
            ("听写全文".into(), "已复制，请确认输入位置后再粘贴".into())
        } else {
            header(&self.cards.batch)
        };
        let mut action = None;
        let mut close = false;
        ui.painter().rect_filled(ui.max_rect(), 0, HUD);
        let content = Frame::NONE.inner_margin(14).show(ui, |ui| {
            ui.set_width(312.);
            ui.spacing_mut().item_spacing = vec2(8., 8.);
            ui.horizontal_top(|ui| {
                ui.colored_label(AMBER, "▤");
                ui.vertical(|ui| {
                    ui.spacing_mut().item_spacing.y = 2.;
                    ui.strong(title);
                    ui.label(RichText::new(detail).size(11.).color(Color32::LIGHT_GRAY));
                });
            });
            Frame::NONE
                .inner_margin(8)
                .fill(Color32::from_gray(59))
                .corner_radius(8)
                .show(ui, |ui| {
                    ui.set_width(296.);
                    egui::ScrollArea::vertical()
                        .id_salt(self.generation)
                        .max_height(144.)
                        .show(ui, |ui| {
                            for (i, card) in self.cards.batch.iter().enumerate() {
                                if n > 1
                                    && let Some(warning) = row_warning(card)
                                {
                                    ui.colored_label(AMBER, RichText::new(warning).size(12.));
                                }
                                ui.horizontal_top(|ui| {
                                    let width = ui.available_width() - if n > 1 { 55. } else { 0. };
                                    ui.allocate_ui(vec2(width, 18.), |ui| {
                                        ui.add(
                                            Label::new(
                                                RichText::new(&card.text)
                                                    .size(13.)
                                                    .color(Color32::WHITE),
                                            )
                                            .wrap()
                                            .selectable(true),
                                        );
                                    });
                                    if n > 1 && ui.small_button(self.label(Some(i))).clicked() {
                                        action = Some(Some(i));
                                    }
                                });
                            }
                        });
                });
            ui.horizontal(|ui| {
                if ui
                    .add_sized(
                        [240., 27.],
                        Button::new(RichText::new(self.label(None)).color(Color32::WHITE))
                            .fill(BLUE),
                    )
                    .clicked()
                {
                    action = Some(None);
                }
                close = ui.add_sized([64., 27.], Button::new("关闭")).clicked();
            });
            let (line, _) = ui.allocate_exact_size(
                vec2(312. * self.cards.remaining_ms() as f32 / 20000., 2.),
                egui::Sense::hover(),
            );
            ui.painter().rect_filled(line, 1, BLUE);
        });
        if let Some(index) = action {
            self.copy(index, now);
        }
        if close {
            self.cards.batch.clear();
        }
        content.response.rect.height().ceil() as u32
    }
}
#[test]
fn drag_and_copy_read_only_body() {
    use egui::{Event, OutputCommand, PointerButton, Pos2, Rect, pos2};
    let ctx = egui::Context::default();
    let mut view = View::default();
    let text = "selection test";
    view.show(
        Some(Card {
            scope: Default::default(),
            text: text.into(),
            reason: Reason::Secure,
            possible_prefix: false,
        }),
        0,
    );
    let mut frame = |events| {
        let mut output = ctx.run_ui(
            egui::RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(340., 310.))),
                events,
                ..Default::default()
            },
            |ui| {
                view.draw(ui, 0);
            },
        );
        output.textures_delta.clear();
        output
    };
    let first = frame(vec![]);
    let body = first
        .shapes
        .iter()
        .find_map(|s| match &s.shape {
            egui::Shape::Text(t) if t.galley.text() == text => Some(t.visual_bounding_rect()),
            _ => None,
        })
        .unwrap();
    let button = |pos, pressed| Event::PointerButton {
        pos,
        button: PointerButton::Primary,
        pressed,
        modifiers: Default::default(),
    };
    let start = pos2(body.left() + 1., body.center().y);
    let end = body.right_center() + vec2(5., 0.);
    frame(vec![Event::PointerMoved(start), button(start, true)]);
    frame(vec![Event::PointerMoved(end)]);
    let mut released = frame(vec![button(end, false)]).platform_output;
    assert!(
        released
            .commands
            .iter()
            .any(|c| matches!(c, OutputCommand::TextSelectionSettled(s) if s == text))
    );
    super::native::filter_card_output(&mut released);
    assert!(!released.commands.iter().any(|c| matches!(
        c,
        OutputCommand::TextSelectionSettled(_) | OutputCommand::CopyText(_)
    )));
    let mut copied = frame(vec![Event::Copy]).platform_output;
    super::native::filter_card_output(&mut copied);
    assert!(
        copied
            .commands
            .iter()
            .any(|c| matches!(c, OutputCommand::CopyText(s) if s == text))
    );
    assert_eq!(view.cards.combined(), text);
}

#[test]
fn new_private_text_does_not_inherit_copy_feedback() {
    let item = Card {
        scope: Default::default(),
        text: "甲".into(),
        reason: Reason::Secure,
        possible_prefix: false,
    };
    assert_eq!(
        header(std::slice::from_ref(&item)).0,
        "当前输入框不适合自动输入"
    );
    let mut view = View::default();
    view.show(Some(item.clone()), 0);
    view.feedback = Some((true, 1600));
    view.row_feedback.insert(0, (true, 1600));
    assert_eq!(view.label(Some(0)), "已复制");
    view.show(Some(item), 1000);
    assert_eq!(view.label(Some(0)), "复制");
    view.tick(2000);
    assert_eq!(view.label(None), "全部复制");
    assert_eq!(view.cards.combined(), "甲甲");
    assert!(view.feedback.is_none());
}

#[test]
fn batch_warning_survives_reordering_reopen_and_copy() {
    use lingnan_core::insertion::CardScope;
    for reverse in [false, true] {
        let mut view = View::default();
        let mut cards = [
            Card {
                scope: CardScope::Session(1),
                text: "前缀和全文".into(),
                reason: Reason::Partial,
                possible_prefix: true,
            },
            Card {
                scope: CardScope::Session(2),
                text: "残稿".into(),
                reason: Reason::Incomplete,
                possible_prefix: false,
            },
            Card {
                scope: CardScope::Session(3),
                text: "普通".into(),
                reason: Reason::Unsupported,
                possible_prefix: false,
            },
        ];
        if reverse {
            cards.reverse();
        }
        for card in cards.iter().cloned() {
            view.show(Some(card), 0);
        }
        for reopened in [false, true] {
            if reopened {
                view.cards.batch.clear();
                view.show(None, 10);
            }
            let (title, detail) = header(&view.cards.batch);
            assert!(!title.contains("没有插入") && detail.contains("避免重复"));
            for (i, item) in view.cards.batch.iter().enumerate() {
                if item.possible_prefix {
                    assert!(row_warning(item).unwrap().contains("可能已输入"));
                }
                if item.reason == Reason::Incomplete {
                    assert!(row_warning(item).unwrap().contains("残稿"));
                }
                assert!(copy_selection(&view.cards, Some(i), |s| s == cards[i].text));
            }
            assert!(copy_selection(&view.cards, None, |s| s
                == if reverse {
                    "普通残稿前缀和全文"
                } else {
                    "前缀和全文残稿普通"
                }));
        }
    }
}

#[test]
fn single_segment_warns_about_possible_insertion() {
    for reason in [
        Reason::Secure,
        Reason::Unknown,
        Reason::Elevated,
        Reason::Incomplete,
        Reason::Unverified,
        Reason::Partial,
    ] {
        let (title, detail) = header(&[Card {
            scope: lingnan_core::insertion::CardScope::Segment(1),
            text: "甲".into(),
            reason,
            possible_prefix: true,
        }]);
        assert!(!title.contains("没有"));
        assert!(detail.contains("可能已有部分文字") && detail.contains("核对"));
    }
}
