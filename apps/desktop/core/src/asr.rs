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
}
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Failure {
    Network,
    Status(u16),
    Invalid,
}
impl Failure {
    pub fn retryable(self) -> bool {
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
impl Asr {
    pub fn new(url: &str, token: Option<String>) -> Result<Self> {
        let mut base = Url::parse(url)?;
        let local = matches!(base.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
        ensure!(
            base.username().is_empty()
                && base.password().is_none()
                && base.query().is_none()
                && base.fragment().is_none()
                && (base.scheme() == "https" || local && base.scheme() == "http"),
            "远程 ASR 需要 HTTPS，地址不得含凭据、查询或片段"
        );
        let prefix = base.path().trim_end_matches('/').trim_end_matches("/v1");
        base.set_path(&format!("{prefix}/v1/"));
        let client = Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .build()?;
        Ok(Self {
            client,
            base,
            token,
        })
    }
    async fn request(
        &self,
        mut req: reqwest::RequestBuilder,
        timeout: u64,
    ) -> Result<Value, Failure> {
        if let Some(key) = &self.token {
            req = req.bearer_auth(key)
        }
        let response = req.timeout(Duration::from_secs(timeout)).send().await?;
        if response.status() != 200 {
            return Err(Failure::Status(response.status().as_u16()));
        }
        response.json().await.map_err(Into::into)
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
            .text("model", "Qwen3-ASR-1.7B");
        if let Some(value) = bias(context, None) {
            form = form
                .text("context", value.to_owned())
                .text("prompt", value.to_owned());
        }
        let req = self
            .client
            .post(self.base.join("audio/transcriptions").unwrap())
            .multipart(form);
        self.request(req, timeout).await?["text"]
            .as_str()
            .map(|s| s.trim().to_owned())
            .ok_or(Failure::Invalid)
    }
    pub async fn transcribe(
        &self,
        audio: &[u8],
        context: Option<&str>,
        mode: Mode,
        retry: bool,
    ) -> Result<String, Failure> {
        let seconds = if retry {
            10
        } else {
            match mode {
                Mode::Standard => 30,
                Mode::Realtime => 8,
                Mode::Hybrid => 10,
            }
        };
        let work = async {
            match self.once(audio, context, seconds).await {
                Err(e) if e.retryable() => {
                    tokio::time::sleep(Duration::from_millis(500)).await;
                    self.once(audio, context, seconds).await
                }
                result => result,
            }
        };
        if retry || mode == Mode::Hybrid {
            tokio::time::timeout(Duration::from_secs(12), work)
                .await
                .unwrap_or(Err(Failure::Network))
        } else {
            work.await
        }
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
                                )
                            }
                            assert!(
                                payload.contains("Qwen3-ASR-1.7B") && payload.contains("audio/wav")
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
            api.transcribe(b"audio", Some("Claude Code"), Mode::Realtime, false)
                .await
                .unwrap(),
            "hi"
        );
        assert_eq!(
            api.transcribe(b"audio", None, Mode::Standard, false).await,
            Err(Failure::Status(401))
        );
        server.join().unwrap()
    }
}
