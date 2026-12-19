use crate::config::Mode;
use anyhow::{Result, ensure};
use reqwest::{
    Client, Url,
    multipart::{Form, Part},
};
use serde_json::Value;
use std::time::Duration;

#[derive(Clone)]
pub struct Asr {
    client: Client,
    base: Url,
    token: Option<String>,
    model: String,
    context: bool,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    Automatic,
    Manual,
    Retry,
}

#[derive(Debug, PartialEq, Eq, Clone)]
pub enum Failure {
    Network,
    Status(u16),
    Invalid,
    Incomplete(String),
}
impl Failure {
    pub fn retryable(&self) -> bool {
        matches!(
            self,
            Self::Network | Self::Status(408 | 429 | 500 | 502 | 503 | 504)
        )
    }
}
impl From<reqwest::Error> for Failure {
    fn from(e: reqwest::Error) -> Self {
        if e.is_timeout() || e.is_connect() || e.is_body() || e.is_request() {
            Self::Network
        } else {
            Self::Invalid
        }
    }
}
/// Match server.py: a nonempty whitespace context masks prompt before trimming.
pub fn bias<'a>(context: Option<&'a str>, prompt: Option<&'a str>) -> Option<&'a str> {
    context
        .filter(|v| !v.is_empty())
        .or(prompt)
        .map(str::trim)
        .filter(|v| !v.is_empty())
}
// Desktop uploads 16 kHz mono PCM16 WAV. Read the data length rather than
// charging header bytes to the audio budget.
fn recognition_seconds(audio: &[u8]) -> u64 {
    let Ok(wav) = hound::WavReader::new(std::io::Cursor::new(audio)) else {
        return 20;
    };
    let rate = u64::from(wav.spec().sample_rate.max(1));
    (u64::from(wav.duration()) * 5)
        .div_ceil(2 * rate)
        .clamp(20, 60)
}

/// Keep credentials, query strings and transcripts out of tray metadata.
pub fn endpoint_summary(url: &str) -> String {
    let Ok(base) = Url::parse(url) else {
        return "配置无效".into();
    };
    let host = base.host_str().unwrap_or_default();
    let local = matches!(host, "localhost" | "127.0.0.1" | "[::1]");
    let ip = host.parse::<std::net::Ipv4Addr>().ok();
    let kind = if local || ip.is_some_and(|ip| ip.is_loopback()) {
        "本地"
    } else if ip.is_some_and(|ip| ip.is_private()) {
        "局域网"
    } else {
        "自定义"
    };
    let port = base.port().map(|p| format!(":{p}")).unwrap_or_default();
    format!("{kind} · {host}{port}{}", base.path().trim_end_matches('/'))
}

pub(crate) fn service_url(url: &str) -> Result<(Url, bool)> {
    let base = Url::parse(url)?;
    let local = matches!(base.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    ensure!(
        base.username().is_empty()
            && base.password().is_none()
            && base.query().is_none()
            && base.fragment().is_none()
            && (base.scheme() == "https" || local && base.scheme() == "http"),
        "远程服务需要 HTTPS，地址不得含凭据、查询或片段"
    );
    Ok((base, local))
}
fn base_url(url: &str) -> Result<(Url, bool)> {
    let (mut base, local) = service_url(url)?;
    let prefix = base.path().trim_end_matches('/').trim_end_matches("/v1");
    base.set_path(&format!("{prefix}/v1/"));
    Ok((base, local))
}
pub fn endpoint_preview(url: &str) -> Result<(Url, Url)> {
    let (base, _) = base_url(url)?;
    Ok((base.join("audio/transcriptions")?, base.join("models")?))
}
impl Asr {
    pub fn new(url: &str, token: Option<String>) -> Result<Self> {
        let (base, local) = base_url(url)?;
        let client = Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .build()?;
        Ok(Self {
            client,
            base,
            token,
            model: "Qwen3-ASR-1.7B".into(),
            context: local,
        })
    }
    pub fn fallback_summary(&self) -> String {
        format!(
            "备用服务（{}），主服务恢复后自动切回",
            self.base.host_str().unwrap_or("备用端点")
        )
    }
    pub fn configured(mut self, model: &str, extension: Option<bool>) -> Result<Self> {
        ensure!(!model.trim().is_empty(), "需要模型名");
        self.model = model.trim().into();
        if let Some(flag) = extension {
            self.context = flag
        }
        Ok(self)
    }
    async fn request(
        &self,
        mut req: reqwest::RequestBuilder,
        timeout: u64,
    ) -> Result<Value, Failure> {
        if let Some(key) = &self.token {
            req = req.bearer_auth(key)
        }
        let mut response = req.timeout(Duration::from_secs(timeout)).send().await?;
        if response.status() != 200 {
            return Err(Failure::Status(response.status().as_u16()));
        }
        let mut data = Vec::new();
        while let Some(chunk) = response.chunk().await? {
            if data.len() + chunk.len() > 1024 * 1024 {
                return Err(Failure::Invalid);
            }
            data.extend_from_slice(&chunk)
        }
        serde_json::from_slice(&data).map_err(|_| Failure::Invalid)
    }
    /// Startup needs only the HTTP status and must not forward any ASR token.
    pub async fn models_status(&self, timeout: Duration) -> reqwest::Result<u16> {
        let response = self
            .client
            .get(self.base.join("models").unwrap())
            .timeout(timeout)
            .send()
            .await?;
        Ok(response.status().as_u16())
    }
    pub async fn models(&self) -> Result<String, Failure> {
        let req = self.client.get(self.base.join("models").unwrap());
        self.request(req, 5).await?["data"][0]["id"]
            .as_str()
            .map(str::to_owned)
            .ok_or(Failure::Invalid)
    }
    async fn once(
        &self,
        audio: &[u8],
        context: Option<&str>,
        timeout: u64,
    ) -> Result<String, Failure> {
        let file = Part::bytes(audio.to_vec())
            .file_name("audio.wav")
            .mime_str("audio/wav")?;
        let mut form = Form::new()
            .part("file", file)
            .text("model", self.model.clone());
        if let Some(value) = bias(context, None) {
            if self.context {
                form = form.text("context", value.to_owned());
            }
            form = form.text("prompt", value.to_owned());
        }
        let req = self
            .client
            .post(self.base.join("audio/transcriptions").unwrap())
            .multipart(form);
        Self::parse(self.request(req, timeout).await?)
    }
    fn parse(response: Value) -> Result<String, Failure> {
        let text = response["text"]
            .as_str()
            .ok_or(Failure::Invalid)?
            .trim()
            .to_owned();
        if let Some(reason) = response.get("stopped")
            && reason != "eos"
        {
            return Err(Failure::Incomplete(text));
        }
        if crate::filter::chinese_loop(&text) {
            return Err(Failure::Incomplete(text));
        }
        Ok(text)
    }
    pub async fn transcribe(
        &self,
        audio: &[u8],
        context: Option<&str>,
        mode: Mode,
        source: Source,
    ) -> Result<String, Failure> {
        let seconds = recognition_seconds(audio);
        let budget = Duration::from_secs(seconds);
        let started = tokio::time::Instant::now();
        let work = async {
            match self.once(audio, context, seconds).await {
                Err(e)
                    if e.retryable()
                        && (source == Source::Automatic && mode != Mode::Hybrid
                            || started.elapsed() < Duration::from_millis(1500)) =>
                {
                    tokio::time::sleep(Duration::from_millis(500)).await;
                    self.once(audio, context, seconds).await
                }
                result => result,
            }
        };
        tokio::time::timeout(budget, work)
            .await
            .unwrap_or(Err(Failure::Network))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{Read, Write},
        net::TcpListener,
    };
    #[test]
    fn recognition_budget_tracks_pcm_duration() {
        for (samples, seconds) in [(16000, 20), (283680, 45), (4800000, 60)] {
            let wav = crate::audio::wav(&vec![0.; samples]).unwrap();
            assert_eq!(recognition_seconds(&wav), seconds);
        }
    }
    #[test]
    fn chinese_eos_loop_is_reviewable_even_on_older_servers() {
        for text in [
            "你好".repeat(36),
            "谢谢大家，".repeat(16),
            format!("{}你们{}", "你好".repeat(18), "你好".repeat(17)),
        ] {
            assert_eq!(
                Asr::parse(serde_json::json!({"text": text, "stopped":"eos"})),
                Err(Failure::Incomplete(text))
            );
        }
        let valid = "谢谢大家。今天我们讨论中文语音识别的常见问题，稍后会请大家说明各自的看法。";
        assert_eq!(
            Asr::parse(serde_json::json!({"text":valid,"stopped":"eos"})),
            Ok(valid.into())
        );
    }
    #[test]
    fn numbered_and_lettered_groups_are_not_chinese_loops() {
        for labels in [
            (1..=16).map(|i| format!("第{i}组")).collect::<Vec<_>>(),
            ('A'..='P').map(|i| format!("第{i}组")).collect(),
        ] {
            let text = labels.join("，");
            assert_eq!(
                Asr::parse(serde_json::json!({"text":text,"stopped":"eos"})),
                Ok(text)
            );
        }
    }
    #[test]
    fn stop_reason_and_endpoint_profiles() {
        for reason in ["cancelled", "deadline", "max_tokens", "unknown"] {
            assert_eq!(
                Asr::parse(serde_json::json!({"text":"draft","stopped":reason})),
                Err(Failure::Incomplete("draft".into()))
            )
        }
        let a = Asr::new("https://example.com", None)
            .unwrap()
            .configured("remote", None)
            .unwrap();
        let b = Asr::new("https://backup.example.com", None)
            .unwrap()
            .configured("backup", Some(true))
            .unwrap();
        assert!(!a.context && b.context);
        assert_ne!(a.model, b.model)
    }
    #[test]
    fn hotword_priority_and_privacy() {
        assert_eq!(bias(Some(" context "), Some("prompt")), Some("context"));
        assert_eq!(bias(Some(" "), Some("prompt")), None);
        assert_eq!(bias(Some(""), Some("prompt")), Some("prompt"));
        assert!(Asr::new("http://example.com", None).is_err());
        assert!(Asr::new("https://a:b@example.com", None).is_err());
    }
    #[tokio::test]
    async fn wire_contract() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let api = Asr::new(
            &format!("http://{}/v1", listener.local_addr().unwrap()),
            None,
        )
        .unwrap();
        let server = std::thread::spawn(move || {
            for (status, body) in [
                (200, r#"{"data":[{"id":"test"}]}"#),
                (503, "{}"),
                (200, r#"{"text":" hi "}"#),
                (401, "{}"),
                (200, r#"{"text":"remote"}"#),
                (503, "{}"),
                (200, r#"{"text":"recovered"}"#),
            ] {
                let (mut socket, _) = listener.accept().unwrap();
                let mut data = vec![];
                loop {
                    let mut buf = [0; 4096];
                    let n = socket.read(&mut buf).unwrap();
                    assert_ne!(n, 0);
                    data.extend_from_slice(&buf[..n]);
                    let req = String::from_utf8_lossy(&data);
                    if let Some((head, payload)) = req.split_once("\r\n\r\n") {
                        let len = head
                            .to_lowercase()
                            .lines()
                            .find_map(|l| {
                                l.strip_prefix("content-length: ")
                                    .map(|s| s.parse::<usize>().unwrap())
                            })
                            .unwrap_or(0);
                        if payload.len() < len {
                            continue;
                        }
                        if req.starts_with("GET") {
                            assert!(req.starts_with("GET /v1/models "))
                        } else {
                            assert!(req.starts_with("POST /v1/audio/transcriptions "));
                            for field in ["context", "prompt"] {
                                assert_eq!(
                                    payload
                                        .contains(&format!("name=\"{field}\"\r\n\r\nClaude Code")),
                                    status != 401
                                        && (field == "prompt" || !body.contains("remote"))
                                )
                            }
                            assert!(
                                payload.contains(if body.contains("remote") {
                                    "remote-model"
                                } else {
                                    "Qwen3-ASR-1.7B"
                                }) && payload.contains("audio/wav")
                            )
                        }
                        break;
                    }
                }
                write!(socket,"HTTP/1.1 {status} mock\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",body.len()).unwrap();
            }
        });
        assert_eq!(api.models().await.unwrap(), "test");
        assert_eq!(
            api.transcribe(
                b"audio",
                Some("Claude Code"),
                Mode::Realtime,
                Source::Automatic
            )
            .await
            .unwrap(),
            "hi"
        );
        assert_eq!(
            api.transcribe(b"audio", None, Mode::Standard, Source::Automatic)
                .await,
            Err(Failure::Status(401))
        );
        let remote = api.clone().configured("remote-model", Some(false)).unwrap();
        assert_eq!(
            remote
                .transcribe(
                    b"audio",
                    Some("Claude Code"),
                    Mode::Standard,
                    Source::Manual
                )
                .await
                .unwrap(),
            "remote"
        );
        assert_eq!(
            api.transcribe(
                b"audio",
                Some("Claude Code"),
                Mode::Standard,
                Source::Manual
            )
            .await,
            Ok("recovered".into())
        );
        server.join().unwrap()
    }
}

#[test]
fn tray_loopback_is_local_regardless_of_port() {
    for host in ["127.0.0.1", "localhost", "[::1]", "127.0.0.2"] {
        for port in ["", ":19527", ":19528", ":65535"] {
            assert_eq!(
                endpoint_summary(&format!("https://{host}{port}/v1")),
                format!("本地 · {host}{port}/v1")
            );
        }
    }
    assert_eq!(
        endpoint_summary("http://127.0.0.1:19528"),
        "本地 · 127.0.0.1:19528"
    );
    assert_eq!(
        endpoint_summary("https://192.168.0.2:19527"),
        "局域网 · 192.168.0.2:19527"
    );
}

#[test]
fn custom_endpoints_do_not_infer_provider_or_primary_location() {
    assert_eq!(
        endpoint_summary("https://100.100.10.1"),
        "自定义 · 100.100.10.1"
    );
    assert_eq!(
        Asr::new("https://backup.example", None)
            .unwrap()
            .fallback_summary(),
        "备用服务（backup.example），主服务恢复后自动切回"
    );
}
