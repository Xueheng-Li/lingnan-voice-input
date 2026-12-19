use anyhow::{Context, Result, ensure};
use egui::{Button, RichText, TextEdit, Ui};
use lingnan_core::{
    asr::Asr,
    config::{Config, Engine, flatten},
};
use std::{
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};
use unicode_segmentation::UnicodeSegmentation;

pub fn default_path() -> Result<PathBuf> {
    #[cfg(windows)]
    let root = std::env::var_os("APPDATA").map(PathBuf::from);
    #[cfg(unix)]
    let root = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")));
    Ok(root
        .context("请用 --config 指定配置文件")?
        .join("Voice2Text/config.json"))
}

fn read(path: &Path, optional: bool) -> Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(data) => Ok(Some(data)),
        Err(e) if optional && e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

fn decode(data: Option<&[u8]>) -> Result<Config> {
    Ok(match data {
        Some(raw) => serde_json::from_slice(raw)?,
        None => Config::default(),
    })
}

pub fn load(path: &Path, optional: bool) -> Result<Config> {
    decode(read(path, optional)?.as_deref())
}

use lingnan_platform::tray::{self, Change, Publisher};

pub fn configure(path: PathBuf, change: Change, tray: &Publisher) -> Result<()> {
    let mut edit = Editor::open(path, true)?;
    change.apply(&mut edit.config);
    edit.tray = Some(tray.clone());
    edit.save()
}

pub struct Editor {
    pub tray: Option<Publisher>,
    path: PathBuf,
    original: Option<Vec<u8>>,
    config: Config,
    key: String,
    pub words: bool,
    feedback: String,
    pub discard: bool,
    reset: bool,
    token: String,
    saved_token: String,
    token_unavailable: bool,
    focus_url: bool,
    pub focus_hotkey: bool,
    custom: bool,
}
impl Editor {
    pub fn open(path: PathBuf, words: bool) -> Result<Self> {
        let original = read(&path, true)?;
        let config = decode(original.as_deref())?;
        let token = if words {
            Ok(None)
        } else {
            crate::credentials::stored(&config)
        };
        let token_unavailable = token.is_err();
        let feedback = token
            .as_ref()
            .err()
            .map(ToString::to_string)
            .unwrap_or_default();
        let saved_token = token.unwrap_or_default().unwrap_or_default();
        Ok(Self {
            token: saved_token.clone(),
            saved_token,
            token_unavailable,
            focus_url: !words,
            focus_hotkey: false,
            custom: false,
            tray: None,
            path,
            original,
            key: config.hotkey.to_string(),
            config,
            words,
            feedback,
            discard: false,
            reset: false,
        })
    }
    pub fn title(&self) -> &'static str {
        if self.words {
            tray::HOTWORDS
        } else {
            tray::SETTINGS
        }
    }
    pub fn reload_if_clean(&mut self) -> Result<()> {
        if !self.dirty() && read(&self.path, true)? != self.original {
            let mut latest = Self::open(self.path.clone(), self.words)?;
            latest.tray = self.tray.clone();
            *self = latest;
        }
        Ok(())
    }
    pub fn dirty(&self) -> bool {
        let original = decode(self.original.as_deref()).unwrap();
        self.token != self.saved_token
            || self.key != original.hotkey.to_string()
            || serde_json::to_value(&self.config).ok() != serde_json::to_value(original).ok()
    }
    fn merge_changes(&mut self) -> Result<()> {
        let bytes = read(&self.path, true)?;
        if bytes == self.original {
            return Ok(());
        }
        ensure!(bytes.is_some(), "配置已删除，请重新打开");
        let original = decode(self.original.as_deref())?;
        if !self.words {
            let latest = decode(bytes.as_deref())?;
            ensure!(
                latest.asr_credential == original.asr_credential
                    && latest.asr_base_url == original.asr_base_url,
                "服务或令牌已更改，请重新打开"
            );
        }
        let before = serde_json::to_value(&original)?;
        let mut current = serde_json::to_value(decode(bytes.as_deref())?)?;
        let draft = serde_json::to_value(&self.config)?;
        for (key, value) in draft.as_object().unwrap() {
            if before[key] != *value {
                ensure!(
                    before[key] == current[key] || current[key] == *value,
                    "配置已更改，请重新打开"
                );
                current[key] = value.clone();
            }
        }
        let merged: Config = serde_json::from_value(current)?;
        if self.key == original.hotkey.to_string() {
            self.key = merged.hotkey.to_string();
        } else {
            ensure!(original.hotkey == merged.hotkey, "热键已更改，请重新打开");
        }
        self.config = merged;
        self.original = bytes;
        Ok(())
    }
    fn save_services(&mut self) -> Result<()> {
        let original = decode(self.original.as_deref())?;
        ensure!(
            !self.token_unavailable || !self.token.trim().is_empty(),
            "请重新填写访问令牌或恢复默认"
        );
        if self.tray.is_some() {
            self.merge_changes()?;
        }
        ensure!(
            self.config.asr_credential == original.asr_credential,
            "访问令牌已更改，请重新打开"
        );
        let url = &mut self.config.asr_base_url;
        *url = url.trim().trim_end_matches('/').to_owned();
        if url.is_empty() {
            *url = Config::default().asr_base_url;
        }
        lingnan_core::asr::endpoint_preview(url)?;
        self.token = self.token.trim().to_owned();
        ensure!(
            self.token.bytes().all(|b| b.is_ascii_graphic()),
            "访问令牌需为无空格的可打印 ASCII 字符"
        );
        if self.token == self.saved_token
            && (self.token.is_empty() || self.config.asr_base_url == original.asr_base_url)
        {
            return self.save();
        }
        ensure!(
            self.token.is_empty()
                || self.token != self.saved_token
                || self.config.asr_base_url == original.asr_base_url,
            "地址已改变，请清空或更换访问令牌"
        );
        crate::credentials::replace(&self.config.clone(), &self.token.clone(), |id| {
            self.config.asr_credential = id;
            if let Err(err) = self.save() {
                self.config.asr_credential = original.asr_credential;
                return Err(err);
            }
            Ok(())
        })?;
        self.saved_token.clone_from(&self.token);
        self.token_unavailable = false;
        Ok(())
    }
    fn save(&mut self) -> Result<()> {
        // Independently open windows may change different fields. Rebase
        // non-overlapping edits, but keep the final compare-before-replace.
        if self.tray.is_some() {
            self.merge_changes()?;
        }
        let c = &mut self.config;
        ensure!(
            self.key.len() == 1 && self.key.as_bytes()[0].is_ascii_alphabetic(),
            "热键需为英文字母"
        );
        c.hotkey = self.key.to_ascii_uppercase().chars().next().unwrap();
        self.key = c.hotkey.to_string();
        c.asr_base_url = c.asr_base_url.trim().to_owned();
        Asr::new(&c.asr_base_url, None)?.configured(&c.asr_model, c.asr_context)?;
        let mut json: serde_json::Value =
            serde_json::from_slice(self.original.as_deref().unwrap_or(b"{}"))?;
        // Keep extension keys from newer clients. Never read credentials from the environment here.
        json.as_object_mut()
            .context("配置必须为对象")?
            .extend(serde_json::to_value(c)?.as_object().unwrap().clone());
        let bytes = serde_json::to_vec_pretty(&json)?;
        let parent = self
            .path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        fs::create_dir_all(parent)?;
        use std::io::Write;
        let mut temp = tempfile::NamedTempFile::new_in(parent)?;
        temp.write_all(&bytes)?;
        temp.as_file().sync_all()?;
        // A tray click and an editor save can arrive on different threads.
        static WRITE: std::sync::Mutex<()> = std::sync::Mutex::new(());
        let _guard = WRITE.lock().unwrap();
        ensure!(
            read(&self.path, true)? == self.original,
            "配置已更改，请重新打开"
        );
        temp.persist(&self.path)?;
        if let Some(tray) = &self.tray {
            tray.send_modify(|s| s.refresh(&self.config));
        }
        self.original = Some(bytes);
        Ok(())
    }
    pub fn draw(&mut self, ui: &mut Ui) -> bool {
        let mut close = false;
        let frame =
            egui::Frame::central_panel(ui.style()).inner_margin(if self.words { 16 } else { 20 });
        egui::CentralPanel::default().frame(frame).show(ui, |ui| {
            ui.spacing_mut().item_spacing = egui::vec2(8., 6.);

            let body_height = ui.available_height() - 76.;
            ui.add_enabled_ui(!self.reset && !self.discard, |ui| {
                if self.words {
                    self.words_ui(ui);
                } else {
                    egui::ScrollArea::vertical()
                        .max_height(body_height)
                        .show(ui, |ui| self.asr_ui(ui));
                }
            });
            self.footer(ui, &mut close);
        });
        close
    }
    fn words_ui(&mut self, ui: &mut Ui) {
        let c = &mut self.config;
        ui.strong("编辑 ASR 热词库");
        ui.label("每行一个人名或术语，常用的放在前面。");
        let toggled = ui
            .checkbox(&mut c.hotword_enabled, "随录音发送热词给识别服务")
            .changed();
        ui.weak("开关自动保存，改完词条请点「保存」。下次听写生效。");
        ui.weak("关闭后不发送热词，口语清理时仍会保护词库中的名称。");
        let terms = flatten(&c.hotword_raw_text);
        let count = c.hotword_raw_text.graphemes(true).count();
        let status = format!("{} 个词条 · {count} 字", terms.lines().count());
        if count > 8192 {
            ui.colored_label(super::AMBER, format!("{status}（保存时只保留前 8192 字）"));
        } else {
            ui.label(RichText::new(status).monospace().size(11.));
        }
        egui::Frame::group(ui.style()).show(ui, |ui| {
            egui::ScrollArea::vertical()
                .max_height((ui.available_height() - 105.).max(72.))
                .show(ui, |ui| {
                    ui.add(
                        TextEdit::multiline(&mut c.hotword_raw_text)
                            .font(egui::TextStyle::Monospace)
                            .desired_width(f32::INFINITY)
                            .desired_rows(11)
                            .hint_text("每行输入一个热词，例如：\nQwen3-ASR\n岭南\nClaude Code"),
                    );
                });
        });
        let seed = Config::default().hotword_raw_text;
        ui.weak(if c.hotword_raw_text.trim().is_empty() {
            "词库为空，保存后将不发送热词"
        } else if c.hotword_raw_text.trim() == seed {
            "当前使用默认热词"
        } else {
            "自定义热词"
        });
        if toggled {
            self.persist_toggle();
        }
    }
    fn persist_toggle(&mut self) {
        // Persist only the checkbox. The visible text may be an unsaved draft.
        let mut draft = decode(self.original.as_deref()).unwrap().hotword_raw_text;
        std::mem::swap(&mut self.config.hotword_raw_text, &mut draft);
        if let Err(e) = self.save() {
            self.config.hotword_enabled = !self.config.hotword_enabled;
            self.feedback = format!("保存失败，{e}");
        }
        self.config.hotword_raw_text = draft;
    }
    fn asr_ui(&mut self, ui: &mut Ui) {
        let c = &mut self.config;
        ui.label("录音和启用的热词会发给所选服务。远端地址需使用 HTTPS。");
        egui::Grid::new("asr").spacing([16., 9.]).show(ui, |ui| {
            ui.label("快速选择");
            let default = Config::default().asr_base_url;
            let presets = [
                ("本地（默认）", default.as_str()),
                ("远端 HTTPS 示例", "https://asr.example.com"),
                ("局域网服务示例", "https://192.0.2.10:8990"),
            ];
            let name = presets
                .iter()
                .find(|(_, url)| *url == c.asr_base_url)
                .map_or("自定义", |(name, _)| *name);
            egui::ComboBox::from_id_salt("service")
                .width(350.)
                .selected_text(if self.custom { "自定义" } else { name })
                .show_ui(ui, |ui| {
                    for (name, url) in presets {
                        if ui
                            .selectable_value(&mut c.asr_base_url, url.into(), name)
                            .clicked()
                        {
                            self.custom = false;
                            self.feedback.clear();
                        }
                    }
                    if ui.selectable_label(name == "自定义", "自定义").clicked() {
                        self.custom = true;
                        self.focus_url = true;
                    }
                });
            ui.end_row();
            ui.label("基础地址");
            let response = ui.add(
                TextEdit::singleline(&mut c.asr_base_url)
                    .hint_text(default)
                    .id(egui::Id::unique("base_url"))
                    .desired_width(350.),
            );
            if std::mem::take(&mut self.focus_url) {
                response.request_focus();
            }
            if response.changed() {
                self.custom = false;
                self.feedback.clear();
            }
            ui.end_row();
        });
        ui.weak("只需填写基础地址，程序会自动使用 /v1/audio/transcriptions 和 /v1/models。");
        match lingnan_core::asr::endpoint_preview(c.asr_base_url.trim()) {
            Ok((transcribe, health)) => {
                ui.add(egui::Label::new(format!("转写接口: {transcribe}")).truncate());
                ui.add(egui::Label::new(format!("模型列表地址: {health}")).truncate());
            }
            Err(e) => {
                ui.label("转写接口: -");
                ui.label("模型列表地址: -");
                if c.asr_base_url.trim().is_empty() {
                    ui.weak("留空时将使用默认本地地址（http://127.0.0.1:19527）。");
                } else {
                    ui.colored_label(egui::Color32::RED, e.to_string());
                }
            }
        }
        ui.separator();
        ui.horizontal(|ui| {
            ui.label("访问令牌");
            ui.add(
                TextEdit::singleline(&mut self.token)
                    .password(true)
                    .desired_width(350.)
                    .hint_text(if self.token_unavailable {
                        "凭据不可用，请重填或恢复默认"
                    } else {
                        "留空保存会移除已存令牌"
                    }),
            );
        });
        ui.weak("访问令牌保存在系统凭据库，仅用于保存时的地址。");
        if std::env::var_os("ASR_API_KEY").is_some() {
            ui.weak("留空仍优先使用 ASR_API_KEY。更换地址前，请移除或更新该变量并重启。");
        }
        if self
            .tray
            .as_ref()
            .is_some_and(|tray| tray.borrow().endpoint_overridden())
        {
            ui.weak("本次启动优先使用命令行指定的服务地址。");
        }
        ui.separator();
        #[cfg(target_os = "linux")]
        if lingnan_platform::linux::wayland() {
            use lingnan_platform::linux::remote::{self, Status};
            let state = remote::status();
            ui.horizontal(|ui| {
                ui.label(format!("Wayland 自动上屏：{}", state.label()));
                if ui
                    .add_enabled(state != Status::Requesting, Button::new(state.action()))
                    .clicked()
                {
                    remote::authorize()
                }
            });
            use lingnan_platform::linux::accessibility;
            let access = accessibility::status();
            ui.horizontal(|ui| {
                ui.label(access.label());
                if access.can_enable() && ui.button("启用系统辅助功能").clicked() {
                    accessibility::enable();
                }
            });
            if access.can_enable() {
                ui.weak("Kate、Firefox 等需要辅助功能才能识别可写文本框。启用会更改桌面设置，其他辅助应用也能访问控件信息。");
            } else if access == accessibility::Status::Unavailable {
                ui.weak("请在系统设置中启用辅助功能，然后重新打开编辑器。");
            } else if access == accessibility::Status::Enabled {
                ui.weak(if accessibility::writable() {
                    "已检测到可写文本框。"
                } else {
                    "请在编辑器中放置光标。刚启用辅助功能时，请重新打开 Kate 或 Firefox。"
                });
            }
            ui.weak("键盘授权和辅助功能分别设置。无法确认可写控件时请手动复制。");
            ui.ctx()
                .request_repaint_after(std::time::Duration::from_millis(500));
        }
        let section = egui::CollapsingHeader::new("听写").open(self.focus_hotkey.then_some(true));
        section.show(ui, |ui| {
            ui.weak("填写服务提供的模型名。更换本机识别引擎需重新启动服务。");
            egui::Grid::new("models").show(ui, |ui| {
                ui.label("模型名");
                ui.horizontal(|ui| {
                    ui.add(TextEdit::singleline(&mut c.asr_model).desired_width(170.));
                    egui::ComboBox::from_id_salt("backend")
                        .selected_text("快速选择")
                        .show_ui(ui, |ui| {
                            for name in [
                                "Qwen3-ASR-1.7B",
                                "Qwen3-ASR-0.6B",
                                "Qwen3-ASR-0.6B-int8",
                                "faster-whisper-tiny",
                            ] {
                                ui.selectable_value(&mut c.asr_model, name.into(), name);
                            }
                        });
                });
                ui.end_row();
                ui.label("热词接口");
                ui.horizontal(|ui| {
                    for (value, name) in [
                        (None, "自动"),
                        (Some(true), "context + prompt"),
                        (Some(false), "仅 prompt"),
                    ] {
                        ui.radio_value(&mut c.asr_context, value, name);
                    }
                });
                ui.end_row();
            });
            egui::Grid::new("dictation")
                .spacing([16., 9.])
                .show(ui, |ui| {
                    ui.label("听写热键");
                    ui.horizontal(|ui| {
                        ui.label("Ctrl + Shift +");
                        let key = ui.add(
                            TextEdit::singleline(&mut self.key)
                                .desired_width(28.)
                                .char_limit(1),
                        );
                        if std::mem::take(&mut self.focus_hotkey) {
                            key.request_focus();
                            key.scroll_to_me(Some(egui::Align::Center));
                        }
                        #[cfg(unix)]
                        ui.checkbox(&mut c.terminal_gestures, "增强终端 F8 双击 / F9 按住说话");
                    });
                    ui.end_row();
                    ui.label("切段方式");
                    ui.horizontal(|ui| {
                        ui.radio_value(&mut c.segmentation_engine, Engine::Energy, "能量法");
                        ui.radio_value(&mut c.segmentation_engine, Engine::Silero, "Silero VAD");
                    });
                    ui.end_row();
                    ui.label("静音时长");
                    ui.horizontal(|ui| {
                        ui.add_enabled_ui(c.segmentation_engine == Engine::Silero, |ui| {
                            for v in [0.6, 0.8, 1.2] {
                                ui.radio_value(&mut c.vad_silence_seconds, v, format!("{v} 秒"));
                            }
                        });
                    });
                    ui.end_row();
                });
            ui.horizontal(|ui| {
                ui.checkbox(&mut c.remove_disfluencies, "去除语气词和口吃");
                ui.checkbox(&mut c.copy_full_text, "结束后复制全文到剪贴板");
            });
            #[cfg(windows)]
            {
                ui.checkbox(&mut c.auto_send, "停止监听后自动发送");
                ui.weak("自动按回车可能会直接发出聊天消息。");
            }
            ui.weak("热键修改需重启。标准模式下，能量法在静音 1.8 秒后切段。未加载 Silero 时使用能量法。");
        });
    }
    fn reset_address(&mut self) -> Result<()> {
        // Load only persisted configuration. Reset must remain available when
        // the old system credential has been removed or cannot be read.
        let mut reset = Self::open(self.path.clone(), true)?;
        ensure!(reset.original == self.original, "配置已更改，请重新打开");

        let defaults = Config::default();
        reset.config.asr_base_url = defaults.asr_base_url;

        if reset.config.asr_credential.is_some() {
            crate::credentials::replace(&reset.config.clone(), "", |_| {
                reset.config.asr_credential = None;
                reset.save()
            })?;
        } else {
            reset.save()?;
        }
        if let Some(tray) = &self.tray {
            tray.send_modify(|s| s.refresh(&reset.config));
        }
        self.original = reset.original;
        self.config.asr_base_url = reset.config.asr_base_url;
        self.config.asr_credential = None;
        self.token.clear();
        self.saved_token.clear();
        self.token_unavailable = false;
        self.focus_url = true;
        self.custom = false;
        Ok(())
    }
    pub fn request_close(&mut self) {
        self.reset = false;
        self.discard = self.words && self.dirty();
    }
    fn footer(&mut self, ui: &mut Ui, close: &mut bool) {
        ui.separator();
        if self.reset && !self.discard {
            ui.strong("恢复默认热词？");
            ui.label("默认热词将替换当前内容，点「保存」后生效。");
            ui.horizontal(|ui| {
                if ui.button("取消").clicked()
                    || ui.input(|i| {
                        i.key_pressed(egui::Key::Escape) || i.key_pressed(egui::Key::Enter)
                    })
                {
                    self.reset = false;
                }
                if ui.button("恢复").clicked() {
                    self.config.hotword_raw_text = Config::default().hotword_raw_text;
                    self.reset = false;
                    self.feedback.clear();
                }
            });
        } else if self.discard {
            ui.strong("放弃未保存的修改？");
            ui.label("关闭窗口后，当前热词草稿不会保存。");
            ui.horizontal(|ui| {
                if ui.button("继续编辑").clicked()
                    || ui.input(|i| {
                        i.key_pressed(egui::Key::Escape) || i.key_pressed(egui::Key::Enter)
                    })
                {
                    self.discard = false;
                }
                *close = ui.button("放弃修改").clicked();
            });
        } else {
            ui.horizontal(|ui| {
                if ui
                    .button(if self.words {
                        "恢复默认热词"
                    } else {
                        "恢复默认"
                    })
                    .clicked()
                {
                    if self.words {
                        self.reset = true;
                    } else {
                        self.feedback = match self.reset_address() {
                            Ok(()) => "已恢复默认地址并清除已存令牌。".into(),
                            Err(e) => format!("恢复失败，{e}"),
                        };
                    }
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    let enter = !self.words
                        && ui.input_mut(|i| i.consume_key(egui::Modifiers::NONE, egui::Key::Enter));
                    if ui
                        .add_sized(
                            [90., 28.],
                            Button::new(RichText::new("保存").color(egui::Color32::WHITE))
                                .fill(super::BLUE),
                        )
                        .clicked()
                        || enter
                    {
                        let result = if self.words {
                            self.config.hotword_raw_text = self
                                .config
                                .hotword_raw_text
                                .graphemes(true)
                                .take(8192)
                                .collect();
                            self.save()
                        } else {
                            self.custom = false;
                            self.focus_url = true;
                            self.save_services()
                        };
                        self.feedback = match result {
                            Ok(()) => {
                                *close = self.words;
                                if self.words {
                                    "热词已保存，下次听写生效。"
                                } else {
                                    "设置已保存，修改热键后请重启。"
                                }
                                .into()
                            }
                            Err(e) => format!("保存失败，{e}"),
                        }
                    }
                });
            });
            ui.label(&self.feedback);
        }
    }
}

#[test]
fn settings_round_trip_and_conflict() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("config.json");
    fs::write(&file, r#"{"future":42}"#).unwrap();
    let mut edit = Editor::open(file.clone(), true).unwrap();
    edit.config.hotword_raw_text = "岭南\nLingnan\nlingnan".into();
    edit.key = "k".into();
    edit.config.auto_send = true;
    edit.save().unwrap();
    assert!(!edit.dirty());
    let cfg = load(&file, false).unwrap();
    assert_eq!(cfg.hotkey, 'K');
    assert!(cfg.snapshot(false, false).send);
    assert_eq!(cfg.snapshot(false, false).context(), Some("岭南\nLingnan"));
    assert!(
        fs::read_to_string(&file)
            .unwrap()
            .contains("\"future\": 42")
    );
    edit.config.asr_base_url = "http://example.com".into();
    assert!(edit.save().is_err());
    edit.config.asr_base_url = Config::default().asr_base_url;
    fs::write(&file, b"{}").unwrap();
    assert!(edit.save().is_err());
}

#[test]
fn tray_and_both_editors_preserve_unrelated_changes() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("config.json");
    let (tray, mut updates) =
        tokio::sync::watch::channel(tray::State::new(&Config::default(), None));
    let mut settings = Editor::open(file.clone(), false).unwrap();
    let mut words = Editor::open(file.clone(), true).unwrap();
    assert_eq!(settings.title(), "服务地址");
    assert_eq!(words.title(), "ASR 热词库");
    settings.tray = Some(tray.clone());
    words.tray = Some(tray.clone());
    settings.config.asr_base_url = "https://asr.example.com".into();
    words.config.hotword_raw_text = "测试热词".into();
    configure(file.clone(), Change::Clean(false), &tray).unwrap();
    assert!(updates.has_changed().unwrap());
    updates.borrow_and_update();
    configure(
        file.clone(),
        Change::Mode(lingnan_core::config::Mode::Hybrid),
        &tray,
    )
    .unwrap();
    assert!(updates.has_changed().unwrap());
    assert_eq!(
        updates.borrow_and_update().mode,
        lingnan_core::config::Mode::Hybrid
    );
    words.save().unwrap();
    settings.save().unwrap();
    assert!(updates.has_changed().unwrap());
    let saved = load(&file, false).unwrap();
    assert_eq!(saved.hotword_raw_text, "测试热词");
    assert_eq!(saved.asr_base_url, "https://asr.example.com");
    assert!(!saved.remove_disfluencies);
    assert_eq!(saved.transcription_mode, lingnan_core::config::Mode::Hybrid);
    assert_eq!(updates.borrow().mode, saved.transcription_mode);
    settings.config.vad_silence_seconds = 0.6;
    configure(file.clone(), Change::Silence(1200), &tray).unwrap();
    assert!(settings.save().is_err());
    assert_eq!(load(&file, false).unwrap().vad_silence_seconds, 1.2);
}

#[test]
fn opening_and_toggling_keep_the_hotword_draft_separate() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let file = dir.path().join("config.json");
    let mut editor = Editor::open(file.clone(), true)?;
    assert!(!file.exists() && editor.config.hotword_enabled);
    editor.config.hotword_raw_text = "未保存".into();
    editor.config.hotword_enabled = false;
    editor.persist_toggle();
    let saved = load(&file, false)?;
    assert!(!saved.hotword_enabled);
    assert_eq!(saved.hotword_raw_text, Config::default().hotword_raw_text);
    assert_eq!(editor.config.hotword_raw_text, "未保存");
    editor.request_close();
    assert!(editor.discard);
    let mut reopened = Editor::open(file.clone(), true)?;
    assert!(!reopened.config.hotword_enabled);
    reopened.config.hotword_raw_text.clear();
    reopened.save()?;
    assert!(Editor::open(file, true)?.config.hotword_raw_text.is_empty());
    Ok(())
}

#[test]
fn service_save_and_reset_preserve_legacy_meeting_settings() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let file = dir.path().join("config.json");
    let mut editor = Editor::open(file.clone(), false)?;
    editor.config.asr_base_url = "http://asr.example.com".into();
    assert!(editor.save_services().is_err());
    assert!(!file.exists());
    fs::write(
        &file,
        r#"{"diarizationBaseUrl":"invalid","diarizationAutoIdentify":true}"#,
    )?;
    let mut editor = Editor::open(file.clone(), false)?;
    editor.config.asr_base_url = " https://asr.example.com/ ".into();
    editor.save_services()?;
    let saved = load(&file, false)?;
    assert_eq!(saved.asr_base_url, "https://asr.example.com");
    assert_eq!(saved.diarization_base_url, "invalid");
    assert!(saved.diarization_auto_identify);
    editor.reset_address()?;
    let reset = load(&file, false)?;
    assert_eq!(reset.asr_base_url, Config::default().asr_base_url);
    assert_eq!(reset.diarization_base_url, "invalid");
    assert!(reset.diarization_auto_identify);
    Ok(())
}
