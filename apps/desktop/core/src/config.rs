use serde::{Deserialize, Serialize};
use std::{
    collections::HashSet,
    env,
    path::{Path, PathBuf},
};
use unicode_segmentation::UnicodeSegmentation;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    Realtime,
    Hybrid,
    #[default]
    #[serde(other)]
    Standard,
}
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Engine {
    Energy,
    #[default]
    #[serde(other)]
    Silero,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Config {
    pub hotkey: char,
    pub terminal_gestures: bool,
    pub transcription_mode: Mode,
    pub segmentation_engine: Engine,
    pub vad_silence_seconds: f64,
    pub hotword_raw_text: String,
    pub hotword_enabled: bool,
    pub remove_disfluencies: bool,
    #[serde(rename = "aiRefineEnabled")]
    pub auto_polish: bool,
    #[serde(rename = "llmBaseURL", alias = "llmBaseUrl")]
    pub llm_base_url: String,
    pub llm_model: String,
    pub llm_credential: Option<String>,
    pub ai_refine_custom_template: String,
    #[serde(rename = "autoSendAfterStopEnabled")]
    pub auto_send: bool,
    #[serde(rename = "copyFullSessionToClipboardOnStop")]
    pub copy_full_text: bool,
    #[serde(rename = "asrBaseURL")]
    pub asr_base_url: String,
    #[serde(rename = "localAsrDir", default)]
    pub local_asr_dir: Option<String>,
    pub diarization_base_url: String,
    pub diarization_auto_identify: bool,
    pub asr_credential: Option<String>,
    pub asr_model: String,
    pub fallback_model: String,
    pub asr_context: Option<bool>,
    pub fallback_context: Option<bool>,
    #[serde(rename = "preferredInputDeviceUID")]
    pub input_uid: Option<String>,
}
impl Default for Config {
    fn default() -> Self {
        Self {
            hotkey: 'R',
            terminal_gestures: true,
            transcription_mode: Mode::Standard,
            segmentation_engine: Engine::Silero,
            vad_silence_seconds: 0.8,
            hotword_raw_text: include_str!("hotwords.txt").trim().into(),
            hotword_enabled: true,
            remove_disfluencies: true,
            auto_polish: false,
            // An old preference alone must never opt users into a provider.
            llm_base_url: String::new(),
            llm_model: String::new(),
            llm_credential: None,
            ai_refine_custom_template: String::new(),
            auto_send: false,
            copy_full_text: true,
            diarization_base_url: "http://127.0.0.1:19528".into(),
            diarization_auto_identify: false,
            asr_credential: None,
            asr_model: "Qwen3-ASR-1.7B".into(),
            fallback_model: "Qwen3-ASR-1.7B".into(),
            asr_context: None,
            fallback_context: None,
            asr_base_url: "http://127.0.0.1:19527".into(),
            local_asr_dir: None,
            input_uid: None,
        }
    }
}

/// Search explicit overrides, the per-user install and finally a packaged
/// or source checkout relative to the binary. Never search the working directory implicitly.
pub fn resolve_local_asr_dir(configured: Option<&str>, exe_path: Option<&Path>) -> Option<PathBuf> {
    let override_dir = env::var_os("LINGNAN_LOCAL_ASR_DIR")
        .filter(|s| !s.to_string_lossy().trim().is_empty())
        .map(PathBuf::from);
    let configured = configured
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);
    #[cfg(unix)]
    let configured = configured.and_then(|path| match path.strip_prefix("~") {
        Ok(rest) => env::home_dir().map(|home| home.join(rest)),
        Err(_) => Some(path),
    });
    #[cfg(windows)]
    let standard = env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|root| root.join("LingnanVoiceInput/local-asr"));
    #[cfg(unix)]
    let standard = env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| env::home_dir().map(|home| home.join(".local/share")))
        .map(|root| root.join("Voice2Text/local-asr"));
    let bin = exe_path
        .and_then(Path::parent)
        .filter(|p| !p.as_os_str().is_empty());
    [
        override_dir,
        configured,
        standard,
        bin.map(|p| p.join("services/local-asr")),
        bin.map(|p| p.join("local-asr")),
    ]
    .into_iter()
    .flatten()
    .chain(
        bin.into_iter()
            .flat_map(|p| p.ancestors().skip(1).take(5))
            .filter(|p| !p.as_os_str().is_empty())
            .map(|p| p.join("services/local-asr")),
    )
    .find(|p| p.join("server.py").is_file())
}

pub fn flatten(raw: &str) -> String {
    use unicode_normalization::UnicodeNormalization;
    let clipped: String = raw.graphemes(true).take(8192).collect();
    let mut seen = HashSet::new();
    clipped
        .split(['\r', '\n', ',', '，', '、', '；', ';'])
        .map(str::trim)
        .filter(|s| !s.is_empty() && seen.insert(s.to_lowercase().nfc().collect::<String>()))
        .collect::<Vec<_>>()
        .join("\n")
}
#[derive(Clone)]
pub struct Settings {
    pub mode: Mode,
    pub engine: Engine,
    pub silence_ms: usize,
    pub polish: bool,
    pub degraded: bool,
    pub copy: bool,
    pub send: bool,
    terms: String,
    inject: bool,
    filter: bool,
}
impl Config {
    pub fn llm_configured(&self) -> bool {
        !self.llm_model.trim().is_empty()
            && crate::llm::endpoint(&self.llm_base_url).is_ok()
            && match std::env::var_os("LLM_API_KEY") {
                Some(key) => key.to_str().is_some_and(crate::llm::valid_key),
                None => self
                    .llm_credential
                    .as_deref()
                    .is_some_and(|id| !id.is_empty()),
            }
    }
    pub fn snapshot(&self, triple: bool, llm: bool) -> Settings {
        let mode = if triple {
            Mode::Standard
        } else {
            self.transcription_mode
        };
        let silence_ms = [600, 800, 1200]
            .into_iter()
            .find(|&ms| (self.vad_silence_seconds - ms as f64 / 1000.).abs() < 0.001)
            .unwrap_or(800);
        Settings {
            mode,
            engine: self.segmentation_engine,
            silence_ms,
            polish: mode == Mode::Standard && self.auto_polish && llm,
            degraded: triple && !(llm && self.auto_polish),
            copy: self.copy_full_text,
            send: self.auto_send,
            terms: flatten(&self.hotword_raw_text),
            inject: self.hotword_enabled,
            filter: self.remove_disfluencies,
        }
    }
}
impl Settings {
    pub fn context(&self) -> Option<&str> {
        (self.inject && !self.terms.is_empty()).then_some(&self.terms)
    }
    pub fn clean(&self, text: &str) -> String {
        if crate::filter::hallucination(text) {
            return String::new();
        }
        if self.filter {
            crate::filter::clean(text, &self.terms)
        } else {
            text.to_owned()
        }
    }
}

#[test]
fn seed_once_and_disable_bias() {
    let mut c: Config =
        serde_json::from_str(r#"{"hotwordRawText":"","segmentationEngine":"unknown"}"#).unwrap();
    assert_eq!(c.snapshot(false, false).context(), None);
    assert_eq!(c.segmentation_engine, Engine::Silero);
    c.hotword_raw_text = " Claude Code,claude code；璐璐、  中文".into();
    assert_eq!(
        c.snapshot(false, false).context(),
        Some("Claude Code\n璐璐\n中文")
    );
    c.hotword_enabled = false;
    let s = c.snapshot(false, false);
    assert_eq!(s.context(), None);
    assert_eq!(s.clean("璐璐"), "璐璐");
    assert_eq!(flatten("é,e\u{301}"), "é");
    assert_eq!(flatten(&"字".repeat(9000)).chars().count(), 8192)
}
#[test]
fn triple_tap_is_session_only() {
    let c = Config {
        transcription_mode: Mode::Hybrid,
        auto_polish: true,
        ..Config::default()
    };
    assert!(!Config::default().snapshot(true, true).polish);
    let s = c.snapshot(true, false);
    assert_eq!(s.mode, Mode::Standard);
    assert!(s.degraded && !s.polish);
    assert_eq!(c.snapshot(false, true).mode, Mode::Hybrid);
    assert!(!c.snapshot(false, true).polish);
    assert!(c.snapshot(true, true).polish)
}
