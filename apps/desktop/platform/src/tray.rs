//! One menu model for Shell_NotifyIcon and StatusNotifierItem.
//! Only include public metadata. Never send transcripts or hotwords to a tray host.
use crate::desktop::Event;
use lingnan_core::{
    asr::endpoint_summary,
    config::{Config, Engine, Mode},
    vad::{ENERGY_STANDARD_MS, HYBRID_MS, REALTIME_MS},
};

pub const NAME: &str = "Voice2Text";
pub const SETTINGS: &str = "服务地址";
pub const HOTWORDS: &str = "ASR 热词库";
pub const TIERS: [u16; 3] = [600, 800, 1200];
pub mod icon;
#[cfg(any(windows, test))]
pub(crate) mod registration;
use icon::Icon;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Change {
    Mode(Mode),
    Engine(Engine),
    Silence(u16),
    Clean(bool),
    Polish(bool),
    Send(bool),
    Copy(bool),
}
impl Change {
    pub fn apply(self, c: &mut Config) {
        match self {
            Self::Mode(v) => c.transcription_mode = v,
            Self::Engine(v) => c.segmentation_engine = v,
            Self::Silence(ms) => c.vad_silence_seconds = f64::from(ms) / 1000.,
            Self::Polish(v) => c.auto_polish = v,
            Self::Clean(v) => c.remove_disfluencies = v,
            Self::Send(v) => c.auto_send = v,
            Self::Copy(v) => c.copy_full_text = v,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Meeting {
    #[default]
    Idle,
    Recording,
    Processing,
}
impl Meeting {
    pub fn action(self, dictating: bool) -> (&'static str, &'static str, Event, bool) {
        match self {
            Self::Idle => (
                "开始会议录音",
                "Start meeting",
                Event::StartMeeting,
                !dictating,
            ),
            Self::Recording => ("停止会议录音", "Stop meeting", Event::StopMeeting, true),
            Self::Processing => (
                "正在整理会议纪要…",
                "Processing meeting…",
                Event::StopMeeting,
                false,
            ),
        }
    }
}

#[derive(Clone, Default)]
pub struct State {
    pub meeting: Meeting,
    // Compare locally. Never include the URL in a menu or debug output.
    env_llm_url: Option<std::sync::Arc<str>>,
    pub llm_restart_required: bool,
    endpoint: String,
    override_endpoint: Option<String>,
    engine: Engine,
    silence: u16,
    clean: bool,
    pub polish: bool,
    pub llm_configured: bool,
    send: bool,
    copy: bool,
    words: bool,
    pub gui: bool,
    pub recent: usize,
    pub input: Option<String>,
    pub mode: Mode,
    pub fell_back: bool,
    pub backup: Option<String>,
    pub icon: Icon,
}
impl State {
    pub fn new(c: &Config, endpoint: Option<&str>) -> Self {
        let mut state = Self {
            override_endpoint: endpoint.map(endpoint_summary),
            env_llm_url: std::env::var_os("LLM_API_KEY").map(|_| c.llm_base_url.as_str().into()),
            ..Self::default()
        };
        state.refresh(c);
        state
    }
    pub fn endpoint_overridden(&self) -> bool {
        self.override_endpoint.is_some()
    }
    pub fn refresh(&mut self, c: &Config) {
        self.endpoint = self
            .override_endpoint
            .clone()
            .unwrap_or_else(|| endpoint_summary(&c.asr_base_url));
        self.engine = c.segmentation_engine;
        self.mode = c.transcription_mode;
        self.silence = c.snapshot(false, false).silence_ms as u16;
        self.clean = c.remove_disfluencies;
        self.polish = c.auto_polish;
        self.llm_configured = c.llm_configured();
        self.llm_restart_required = self
            .env_llm_url
            .as_deref()
            .is_some_and(|url| url != c.llm_base_url);
        self.send = c.auto_send;
        self.copy = c.copy_full_text;
        self.words = c.hotword_enabled;
    }
}
pub type Updates = tokio::sync::watch::Receiver<State>;
pub type Publisher = tokio::sync::watch::Sender<State>;

#[derive(Debug)]
pub(crate) enum Row {
    Separator,
    Info(String),
    Sub(String, Vec<Row>),
    Action {
        label: String,
        checked: Option<bool>,
        enabled: bool,
        event: Event,
    },
}
fn action(label: &str, event: Event, enabled: bool) -> Row {
    Row::Action {
        label: label.into(),
        event,
        checked: None,
        enabled,
    }
}
fn check(label: &str, event: Event, checked: bool, enabled: bool) -> Row {
    Row::Action {
        label: label.into(),
        event,
        checked: Some(checked),
        enabled,
    }
}
fn seconds(ms: u16) -> String {
    format!("{:.1} 秒", f64::from(ms) / 1000.)
}

fn mode_name(mode: Mode) -> &'static str {
    match mode {
        Mode::Standard => "标准",
        Mode::Realtime => "实时",
        Mode::Hybrid => "混合近实时",
    }
}

impl State {
    pub fn polish_label(&self) -> &'static str {
        if !self.llm_configured {
            "默认使用 AI 润色（LLM 未配置）"
        } else if self.llm_restart_required {
            "默认使用 AI 润色（重启后生效）"
        } else {
            "默认使用 AI 润色"
        }
    }
    pub(crate) fn menu(
        &self,
        status: &str,
        key: Option<&str>,
        active: bool,
        escape: bool,
    ) -> Vec<Row> {
        use Event::{Configure, Settings};
        use Row::{Info, Separator, Sub};
        let (meeting, _, command, enabled) = self.meeting.action(active);
        let mut rows = vec![Info(format!("状态：{status}"))];
        if active && let Some(input) = &self.input {
            rows.push(Info(format!("输入：{input}")))
        }
        let lock = match self.icon {
            Icon::Idle => "麦克风启动中",
            Icon::Processing => "本次听写正在结束",
            _ => "录音中不可切换",
        };
        let group = |mut title: String, mut children: Vec<Row>| {
            if active {
                title.push_str("（当前会话不可切换）");
                children.extend([Separator, Info(lock.into())]);
            }
            Sub(title, children)
        };
        let key_hint = key.unwrap_or("未注册，请使用托盘");
        if !self.gui {
            rows.push(Info("图形界面不可用，设置与热词窗口已停用".into()));
        }
        rows.extend([
            Separator,
            action(
                if active {
                    "停止听写"
                } else {
                    "开始听写"
                },
                Event::Toggle,
                self.meeting == Meeting::Idle && (!active || self.icon != Icon::Processing),
            ),
            action("取消", Event::Cancel, active),
            Separator,
            action(meeting, command, enabled),
            action("打开会议记录文件夹", Event::OpenMeetings, true),
            Separator,
            group(
                "听写热键".into(),
                vec![
                    Info(format!("当前：{key_hint}")),
                    Separator,
                    action("更改听写热键…", Event::HotkeySettings, self.gui && !active),
                ],
            ),
            Separator,
            Info(format!(
                "当前 ASR：{}",
                self.backup.as_ref().unwrap_or(&self.endpoint)
            )),
            Separator,
            action("ASR 服务地址设置…", Settings(false), self.gui && !active),
            Separator,
            check(
                "去除语气词和口吃",
                Configure(Change::Clean(!self.clean)),
                self.clean,
                !active,
            ),
            check(
                self.polish_label(),
                Configure(Change::Polish(!self.polish)),
                self.polish,
                !active && self.llm_configured,
            ),
        ]);
        let silero = self.engine == Engine::Silero;
        let fallback = silero && self.fell_back;
        // The parent rows report actual behavior. Checks are saved preferences
        // for the next session, including the requested Silero retry.
        let method = if silero && !fallback {
            "Silero VAD"
        } else {
            "能量法"
        };
        let pause = match self.mode {
            Mode::Standard if silero && !fallback => self.silence,
            Mode::Standard => ENERGY_STANDARD_MS,
            Mode::Realtime => REALTIME_MS,
            Mode::Hybrid => HYBRID_MS,
        };
        let mut modes = vec![];
        for mode in [Mode::Standard, Mode::Realtime, Mode::Hybrid] {
            let selected = self.mode == mode;
            modes.push(check(
                mode_name(mode),
                Configure(Change::Mode(mode)),
                selected,
                !active,
            ));
            if selected {
                let hint = match mode {
                    Mode::Standard => format!("停顿 {} 后整段转写。", seconds(pause)),
                    Mode::Realtime => format!("停顿 {} 或说满约 3 秒时分段转写。", seconds(pause)),
                    Mode::Hybrid => {
                        format!("停顿 {} 或说满约 9 秒时切段，只插入定稿。", seconds(pause))
                    }
                };
                modes.push(Info(format!("   {hint}")));
            }
        }
        rows.push(group(format!("转写模式：{}", mode_name(self.mode)), modes));
        let mut engines = vec![];
        if fallback {
            engines.extend([
                Info("未加载 Silero，本次按音量切段。下次录音会重新尝试。".into()),
                Separator,
                Info("首选切段方式".into()),
            ]);
        }
        for (engine, name, hint) in [
            (
                Engine::Energy,
                "能量法",
                "按音量判断停顿，标准模式静音 1.8 秒后切段。",
            ),
            (
                Engine::Silero,
                "Silero VAD",
                "用本地 Silero 模型判断是否在说话，标准模式按「静音时长」切段。",
            ),
        ] {
            let selected = self.engine == engine;
            engines.push(check(
                name,
                Configure(Change::Engine(engine)),
                selected,
                !active,
            ));
            if selected && !fallback {
                engines.push(Info(format!("   {hint}")))
            }
        }
        rows.push(group(format!("切段方式：{method}"), engines));
        let mut tiers: Vec<_> = TIERS
            .into_iter()
            .map(|ms| {
                check(
                    &seconds(ms),
                    Configure(Change::Silence(ms)),
                    self.silence == ms,
                    !active && silero,
                )
            })
            .collect();
        tiers.extend([
            Separator,
            Info(
                if fallback {
                    "勾选时长仅在标准模式使用 Silero VAD 时生效。"
                } else if silero {
                    "此设置仅用于标准模式。实时和混合近实时各有固定的静音时长。"
                } else {
                    "仅在切段方式为 Silero VAD 时可用。"
                }
                .into(),
            ),
        ]);
        rows.push(group(format!("静音时长：{}", seconds(pause)), tiers));
        if cfg!(windows) {
            rows.push(check(
                "停止监听后自动发送",
                Configure(Change::Send(!self.send)),
                self.send,
                !active,
            ));
        }
        rows.extend([
            check(
                "结束后复制全文到剪贴板",
                Configure(Change::Copy(!self.copy)),
                self.copy,
                !active,
            ),
            action(
                "编辑 AI 润色模板…",
                Event::Template,
                self.gui && !active && self.llm_configured,
            ),
            // Like NSMenuItem.state this check only reflects the saved preference.
            check(
                "编辑 ASR 热词库…",
                Settings(true),
                self.words,
                self.gui && !active,
            ),
            action("LLM 设置…", Event::LlmSettings, self.gui && !active),
        ]);
        if self.recent > 0 {
            rows.extend([
                Separator,
                action(
                    &format!(
                        "{}最近未插入的文字（{}）",
                        if self.gui { "" } else { "复制" },
                        self.recent
                    ),
                    if self.gui { Event::Review } else { Event::Copy },
                    true,
                ),
            ]);
        }
        rows.extend([
            Separator,
            Info(if active && escape {
                format!("热键：{key_hint} · Esc 取消")
            } else {
                format!("热键：{key_hint}")
            }),
            Info(
                if active && self.icon == Icon::Processing {
                    "正在收尾本次听写，完成后才能再次开始"
                } else if cfg!(windows) && self.send {
                    "停顿时自动转写；结束听写后才发送"
                } else {
                    "停顿时自动转写"
                }
                .into(),
            ),
            Separator,
            action("退出 Voice2Text", Event::Quit, true),
        ]);
        rows
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn actions(rows: &[Row]) -> Vec<(&str, Option<bool>, bool, Event)> {
        let mut output = vec![];
        for row in rows {
            match row {
                Row::Action {
                    label,
                    checked,
                    enabled,
                    event,
                } => output.push((label.as_str(), *checked, *enabled, *event)),
                Row::Sub(_, children) => output.extend(actions(children)),
                _ => (),
            }
        }
        output
    }
    #[test]
    fn meeting_actions_follow_recording_and_dictation() {
        for (meeting, dictating, label, enabled) in [
            (Meeting::Idle, false, "开始会议录音", true),
            (Meeting::Idle, true, "开始会议录音", false),
            (Meeting::Recording, false, "停止会议录音", true),
            (Meeting::Processing, false, "正在整理会议纪要…", false),
        ] {
            let state = State {
                meeting,
                ..State::default()
            };
            let rows = state.menu("", None, dictating, false);
            let a = actions(&rows);
            assert!(a.iter().any(|r| r.0 == label
                && r.2 == enabled
                && matches!(r.3, Event::StartMeeting | Event::StopMeeting)));
            assert!(
                a.iter()
                    .any(|r| matches!(r, ("打开会议记录文件夹", None, true, Event::OpenMeetings)))
            );
            assert!(
                a.iter()
                    .any(|r| matches!(r.3, Event::Toggle) && r.2 == (meeting == Meeting::Idle))
            );
        }
    }
    #[test]
    fn polish_is_a_toggle_and_llm_editors_are_actions() {
        let mut config = Config::default();
        let mut state = State::new(&config, None);
        state.gui = true;
        let menu = state.menu("待命", None, false, false);
        assert!(actions(&menu).iter().any(|row| matches!(
            row,
            (
                "默认使用 AI 润色（LLM 未配置）",
                Some(false),
                false,
                Event::Configure(Change::Polish(true))
            )
        )));
        state.llm_configured = true;
        for active in [false, true] {
            let menu = state.menu("待命", None, active, false);
            let rows = actions(&menu);
            for (label, checked, enabled, event) in rows {
                if let Event::Configure(change @ Change::Polish(_)) = event {
                    assert_eq!(
                        (label, checked, enabled),
                        ("默认使用 AI 润色", Some(false), !active)
                    );
                    if enabled {
                        change.apply(&mut config);
                    }
                }
                if matches!(event, Event::LlmSettings | Event::Template) {
                    assert_eq!((checked, enabled), (None, !active));
                }
            }
        }
        assert!(config.auto_polish);
    }
    #[test]
    fn original_names_grouping_checks_and_history() {
        assert_eq!(
            (NAME, SETTINGS, HOTWORDS),
            ("Voice2Text", "服务地址", "ASR 热词库")
        );
        let mut s = State::new(&Config::default(), None);
        s.gui = true;
        let menu = s.menu("待命", Some("Ctrl+Shift+R"), false, false);
        assert!(matches!(&menu[0],Row::Info(label) if label=="状态：待命"));
        assert!(
            menu.iter()
                .any(|r| matches!(r,Row::Info(t) if t=="当前 ASR：本地 · 127.0.0.1:19527"))
        );
        let a = actions(&menu);
        assert!(
            a.iter()
                .any(|r| matches!(r, ("ASR 服务地址设置…", None, true, Event::Settings(false))))
        );
        assert!(a.iter().any(|r| matches!(
            r,
            ("编辑 ASR 热词库…", Some(true), true, Event::Settings(true))
        )));
        assert!(
            a.iter()
                .any(|r| matches!(r, ("更改听写热键…", None, true, Event::HotkeySettings)))
        );
        assert!(!a.iter().any(|r| matches!(r.3, Event::Review)));
        assert_eq!(
            a.iter()
                .filter(|r| r.1 == Some(true))
                .map(|r| r.0)
                .collect::<Vec<_>>(),
            [
                "去除语气词和口吃",
                "标准",
                "Silero VAD",
                "0.8 秒",
                "结束后复制全文到剪贴板",
                "编辑 ASR 热词库…"
            ]
        );
        assert_eq!(a.last().unwrap().0, "退出 Voice2Text");
        assert_eq!(a.iter().any(|r| r.0 == "停止监听后自动发送"), cfg!(windows));
        s.recent = 2;
        assert!(
            actions(&s.menu("待命", Some("Ctrl+Shift+R"), false, false))
                .iter()
                .any(|r| matches!(r, ("最近未插入的文字（2）", None, true, Event::Review)))
        );
    }
    #[test]
    fn transcription_mode_is_single_select_and_locked_during_dictation() {
        let mut config = Config::default();
        let mut state = State::new(&config, None);
        let choices = [
            (Mode::Standard, "标准", "0.8 秒"),
            (Mode::Realtime, "实时", "0.6 秒"),
            (Mode::Hybrid, "混合近实时", "1.5 秒"),
        ];
        for (mode, name, pause) in choices {
            Change::Mode(mode).apply(&mut config);
            state.refresh(&config);
            for active in [false, true] {
                let menu = state.menu("", None, active, false);
                let suffix = if active {
                    "（当前会话不可切换）"
                } else {
                    ""
                };
                let title = format!("转写模式：{name}{suffix}");
                let rows = menu
                    .iter()
                    .find_map(|row| match row {
                        Row::Sub(label, rows) if label == &title => Some(rows),
                        _ => None,
                    })
                    .unwrap();
                let options = actions(rows);
                assert_eq!(options.len(), choices.len());
                for ((label, checked, enabled, event), (expected, text, _)) in
                    options.into_iter().zip(choices)
                {
                    assert_eq!(
                        (label, checked, enabled),
                        (text, Some(mode == expected), !active)
                    );
                    assert!(matches!(event, Event::Configure(Change::Mode(m)) if m == expected));
                }
                assert!(
                    rows.iter()
                        .any(|row| matches!(row, Row::Info(hint) if hint.contains(pause)))
                );
            }
        }
    }

    #[test]
    fn unavailable_controls_keep_explicit_copy_and_report_actual_keys() {
        let mut s = State::new(&Config::default(), None);
        s.recent = 1;
        let rows = s.menu("待命", None, false, false);
        let a = actions(&rows);
        assert!(a.iter().all(|r| !matches!(
            r.3,
            Event::Settings(_) | Event::HotkeySettings | Event::Review
        ) || !r.2));
        assert!(
            a.iter()
                .any(|r| matches!(r, ("复制最近未插入的文字（1）", None, true, Event::Copy)))
        );
        assert!(
            rows.iter()
                .any(|r| matches!(r,Row::Info(t) if t.contains("未注册")))
        );
        for escape in [true, false] {
            let rows = s.menu("录音中", Some("Meta+V"), true, escape);
            assert!(rows.iter().any(
                |r| matches!(r,Row::Info(t) if t.contains("Meta+V") && t.contains("Esc")==escape)
            ));
        }
    }
    #[test]
    fn fallback_reports_actual_engine_and_pause_without_overwriting_preferences() {
        let mut config = Config::default();
        let mut state = State::new(&config, None);
        let summary = |s: &State| {
            s.menu("待命", None, false, false)
                .into_iter()
                .filter_map(|row| match row {
                    Row::Sub(label, _)
                        if label.starts_with("切段方式：") || label.starts_with("静音时长：") =>
                    {
                        Some(label)
                    }
                    _ => None,
                })
                .collect::<Vec<_>>()
        };
        let pipeline = lingnan_core::vad::Pipeline::new(config.snapshot(false, false), None);
        state.fell_back = pipeline.fell_back();
        assert_eq!(summary(&state), ["切段方式：能量法", "静音时长：1.8 秒"]);
        Change::Silence(1200).apply(&mut config);
        state.refresh(&config);
        assert_eq!(summary(&state)[1], "静音时长：1.8 秒");
        for (mode, expected) in [
            (Mode::Realtime, "静音时长：0.6 秒"),
            (Mode::Hybrid, "静音时长：1.5 秒"),
        ] {
            state.mode = mode;
            assert_eq!(summary(&state)[1], expected);
        }
        state.mode = Mode::Standard;
        state.fell_back = false;
        assert_eq!(
            summary(&state),
            ["切段方式：Silero VAD", "静音时长：1.2 秒"]
        );
        Change::Engine(Engine::Energy).apply(&mut config);
        state.refresh(&config);
        assert_eq!(summary(&state), ["切段方式：能量法", "静音时长：1.8 秒"]);
    }

    #[test]
    fn snapshot_drives_checks_and_locks() {
        let mut c = Config::default();
        let mut s = State::new(&c, Some("https://asr.example.com"));
        for ms in TIERS {
            Change::Silence(ms).apply(&mut c);
            s.refresh(&c);
            let menu = s.menu("待命", Some("Ctrl+Shift+K"), false, false);
            let tiers: Vec<_> = actions(&menu)
                .into_iter()
                .filter(|a| matches!(a.3, Event::Configure(Change::Silence(_))))
                .collect();
            assert_eq!(tiers.len(), 3);
            assert!(tiers.iter().all(|a| a.2 && a.1 == Some(a.0 == seconds(ms))));
        }
        assert_eq!(s.endpoint, "自定义 · asr.example.com");
        s.fell_back = true;
        let previous = s.menu("待命", None, false, false);
        assert!(previous.iter().any(|row|matches!(row,Row::Sub(_,children) if children.iter().any(|r|matches!(r,Row::Info(label) if label.contains("下次录音会重新尝试"))))));
        for face in [
            Icon::Idle,
            Icon::Recording,
            Icon::Recovering,
            Icon::Processing,
        ] {
            s.icon = face;
            let menu = s.menu("听写中…", Some("Ctrl+Shift+K"), true, false);
            assert!(menu.iter().any(
                |r| matches!(r,Row::Sub(label,_) if label=="切段方式：能量法（当前会话不可切换）")
            ));
            for (_, _, enabled, event) in actions(&menu) {
                match event {
                    Event::Settings(_) | Event::HotkeySettings | Event::Configure(_) => {
                        assert!(!enabled)
                    }
                    Event::Cancel => assert!(enabled),
                    Event::Toggle => assert_eq!(enabled, face != Icon::Processing),
                    _ => (),
                }
            }
        }
        Change::Engine(Engine::Energy).apply(&mut c);
        s.refresh(&c);
        assert!(
            actions(&s.menu("待命", Some("Ctrl+Shift+K"), false, false))
                .iter()
                .all(|r| !matches!(r.3, Event::Configure(Change::Silence(_))) || !r.2)
        );
    }
}
