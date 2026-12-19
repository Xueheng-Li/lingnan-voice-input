//! Buffered OpenAI-compatible refinement (LLMService.refineText).
//! Never commit partial output or expose service errors to the UI.
use crate::config::{Config, Mode};
use reqwest::{Client, Url};
use serde_json::{Value, json};
use std::time::Duration;
use unicode_segmentation::UnicodeSegmentation;

const SYSTEM: &str = "你是语音转写润色助手。严格遵循用户消息中的要求，只输出最终润色结果，不解释。";
pub const PLACEHOLDER: &str = "{{TRANSCRIPT}}";
pub const DEFAULT_TEMPLATE: &str = "请将下面的语音转写润色为自然、简洁、忠实原意的书面中文。

要求：
1. 删除口头禅、重复和无意义语气词。
2. 修正明显的语法问题和断句，补全合适的标点。
3. 保留原意，不额外扩写，不总结，不解释。
4. 如果原文已经很通顺，只做必要微调。
5. 只输出润色后的最终文本。

原始转写：
{{TRANSCRIPT}}";

pub fn valid_template(template: &str) -> bool {
    template.contains(PLACEHOLDER) && template.trim().graphemes(true).count() <= 8192
}

pub fn endpoint(base: &str) -> anyhow::Result<Url> {
    let (mut url, _) = crate::asr::service_url(base.trim())?;
    let path = url.path().trim_end_matches('/');
    let suffix = if path.ends_with("/chat/completions") {
        ""
    } else if path.ends_with("/v1") {
        "/chat/completions"
    } else {
        "/v1/chat/completions"
    };
    url.set_path(&format!("{path}{suffix}"));
    Ok(url)
}

pub fn valid_key(key: &str) -> bool {
    !key.is_empty() && key.bytes().all(|b| b.is_ascii_graphic())
}

#[derive(Clone)]
pub struct Refiner {
    client: Client,
    url: Url,
    model: String,
    key: String,
    template: String,
}

impl Refiner {
    pub fn new(cfg: &Config, key: String) -> Option<Self> {
        if !cfg.auto_polish
            || cfg.transcription_mode != Mode::Standard
            || cfg.llm_model.trim().is_empty()
            || !valid_key(&key)
        {
            return None;
        }
        let url = endpoint(&cfg.llm_base_url).ok()?;
        let template = cfg.ai_refine_custom_template.trim();
        let client = Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(15))
            .build()
            .ok()?;
        Some(Self {
            client,
            url,
            model: cfg.llm_model.trim().into(),
            key,
            template: if valid_template(template) {
                template
            } else {
                DEFAULT_TEMPLATE
            }
            .into(),
        })
    }

    pub async fn refine(&self, original: String) -> String {
        self.completion(&original).await.unwrap_or(original)
    }

    async fn completion(&self, original: &str) -> Option<String> {
        let count = original.graphemes(true).count();
        if count < 4
            || original.trim().is_empty()
            || original
                .len()
                .saturating_mul(self.template.matches(PLACEHOLDER).count())
                > 1024 * 1024
        {
            return None;
        }
        let body = json!({
            "model":self.model,
            "messages":[
                {"role":"system","content":SYSTEM},
                {"role":"user","content":self.template.replace(PLACEHOLDER, original)}
            ],
            "temperature":0.2, "max_tokens":(count*2).clamp(256,1024)
        });
        let mut response = self
            .client
            .post(self.url.clone())
            .bearer_auth(&self.key)
            .json(&body)
            .send()
            .await
            .ok()?;
        if response.status() != 200 {
            return None;
        }
        let mut data = Vec::new();
        while let Some(chunk) = response.chunk().await.ok()? {
            if data.len() + chunk.len() > 1024 * 1024 {
                return None;
            }
            data.extend_from_slice(&chunk);
        }
        let json: Value = serde_json::from_slice(&data).ok()?;
        let choice = &json["choices"][0];
        if !choice["finish_reason"].is_null() && choice["finish_reason"] != "stop" {
            return None;
        }
        let content = choice["message"]["content"].as_str()?;
        if self.key.len() >= 8 && content.contains(&self.key) {
            return None;
        }
        clean(content, count)
    }
}

fn clean(mut text: &str, count: usize) -> Option<String> {
    let mut result = String::new();
    while let Some((before, rest)) = text.split_once("<think>") {
        result.push_str(before);
        text = rest.split_once("</think>")?.1;
    }
    result.push_str(text);
    let mut output = result.trim();
    if let Some(fenced) = output.strip_prefix("```") {
        let (lang, body) = fenced.split_once('\n')?;
        if !matches!(lang.trim(), "" | "text" | "plaintext" | "markdown") {
            return None;
        }
        output = body.strip_suffix("```")?.trim();
    }
    let size = output.graphemes(true).count();
    // Reject runaway rewrites, truncated long replies and leaked reasoning.
    if size == 0
        || size > count * 2
        || size * 4 < count
        || output.contains("</think>")
        || output.contains("```")
        || output
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
    {
        return None;
    }
    Some(output.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{Read, Write},
        net::TcpListener,
    };

    #[test]
    fn compatible_urls_and_local_http_only() {
        for (base, path) in [
            ("https://example.org", "/v1/chat/completions"),
            ("https://example.org/api/", "/api/v1/chat/completions"),
            ("https://example.org/api/v1/", "/api/v1/chat/completions"),
            (
                "http://localhost:8000/chat/completions/",
                "/chat/completions",
            ),
            (
                "http://127.0.0.1/v1/chat/completions",
                "/v1/chat/completions",
            ),
            ("http://[::1]/", "/v1/chat/completions"),
        ] {
            assert_eq!(endpoint(base).unwrap().path(), path);
        }
        for bad in [
            "http://example.org",
            "http://localhost.example.org",
            "http://192.168.0.1",
            "https://user@example.org",
            "https://example.org?q=1",
            "https://example.org/#fragment",
            "file:///tmp",
        ] {
            assert!(endpoint(bad).is_err());
        }
    }

    fn config(listener: &TcpListener) -> Config {
        Config {
            auto_polish: true,
            llm_base_url: format!("http://{}", listener.local_addr().unwrap()),
            llm_model: "fixture".into(),
            ..Default::default()
        }
    }

    #[tokio::test]
    async fn disabled_unconfigured_or_short_means_no_connection() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut cfg = config(&listener);
        let build = |cfg: &Config| Refiner::new(cfg, "test".into());
        assert_eq!(build(&cfg).unwrap().refine("你好".into()).await, "你好");
        assert!(Refiner::new(&cfg, String::new()).is_none());
        for mode in [Mode::Hybrid, Mode::Realtime] {
            cfg.transcription_mode = mode;
            assert!(build(&cfg).is_none());
        }
        cfg.transcription_mode = Mode::Standard;
        cfg.auto_polish = false;
        assert!(build(&cfg).is_none());
        cfg.auto_polish = true;
        cfg.llm_model.clear();
        assert!(build(&cfg).is_none());
        listener.set_nonblocking(true).unwrap();
        assert_eq!(
            listener.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }

    const INPUT: &str = "嗯今天下午三点开会 ";
    #[tokio::test]
    async fn wire_and_fallback() {
        for (status, content, finish, expected) in [
            (
                200,
                " <think>过程</think><think>思考</think>今天下午三点开会。 ",
                "stop",
                "今天下午三点开会。",
            ),
            (500, "错误消息", "stop", INPUT),
            (200, "", "stop", INPUT),
            (200, "<think>未结束", "stop", INPUT),
            (200, "今天下午三点", "length", INPUT),
            (
                200,
                "无关的扩写和重复无关的扩写和重复无关的扩写和重复",
                "stop",
                INPUT,
            ),
            (0, "", "", INPUT), // connection lost
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let client = Refiner::new(&config(&listener), "fixture-key".into()).unwrap();
            let server = std::thread::spawn(move || {
                let (mut socket, _) = listener.accept().unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .unwrap();
                let mut request = Vec::new();
                let body = loop {
                    let mut chunk = [0; 4096];
                    let n = socket.read(&mut chunk).unwrap();
                    assert_ne!(n, 0);
                    request.extend_from_slice(&chunk[..n]);
                    if let Some(i) = request.windows(4).position(|v| v == b"\r\n\r\n")
                        && let Ok(body) = serde_json::from_slice::<Value>(&request[i + 4..])
                    {
                        let header = String::from_utf8_lossy(&request[..i]).to_lowercase();
                        assert!(header.starts_with("post /v1/chat/completions "));
                        assert!(header.contains("authorization: bearer fixture-key"));
                        break body;
                    }
                };
                assert_eq!(
                    body,
                    json!({"model":"fixture","messages":[
                    {"role":"system","content":SYSTEM},
                    {"role":"user","content":DEFAULT_TEMPLATE.replace(PLACEHOLDER,INPUT)}
                ],"temperature":0.2,"max_tokens":256})
                );
                if status == 0 {
                    return;
                }
                let body =
                    json!({"choices":[{"finish_reason":finish,"message":{"content":content}}]})
                        .to_string();
                write!(
                    socket,
                    "HTTP/1.1 {status} Status\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )
                .unwrap();
            });
            assert_eq!(client.refine(INPUT.into()).await, expected);
            server.join().unwrap();
        }
    }
    #[tokio::test]
    async fn hanging_server_keeps_input_verbatim() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut client = Refiner::new(&config(&listener), "fixture".into()).unwrap();
        client.client = Client::builder()
            .no_proxy()
            .timeout(Duration::from_millis(100))
            .build()
            .unwrap();
        assert_eq!(client.refine(INPUT.into()).await, INPUT);
        listener.set_nonblocking(true).unwrap();
        assert!(listener.accept().is_ok());
    }
}
