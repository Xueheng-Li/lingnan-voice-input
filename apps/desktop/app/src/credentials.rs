//! The config contains only a random reference. Bind each credential to the
//! exact endpoint so a config edit or --endpoint can never redirect a token.
use anyhow::{Result, anyhow, ensure};
use lingnan_core::{
    config::Config,
    llm::{self, Refiner},
};

const ASR: &str = "Voice2Text.ASR";
const LLM: &str = "Voice2Text.LLM";

fn entry(service: &str, id: &str) -> Result<keyring::Entry> {
    let id = uuid::Uuid::parse_str(id)?;
    keyring::Entry::new(service, &id.to_string()).map_err(|_| anyhow!("系统凭据库不可用"))
}

fn decode(value: &str, endpoint: &str) -> Result<String> {
    let (bound, token): (String, String) =
        serde_json::from_str(value).map_err(|_| anyhow!("访问令牌格式无效"))?;
    ensure!(endpoint == bound, "地址已改变，请重新设置访问令牌");
    Ok(token)
}

pub fn stored(c: &Config) -> Result<Option<String>> {
    read_secret(ASR, c.asr_credential.as_deref(), &c.asr_base_url)
}
fn read_secret(service: &str, id: Option<&str>, url: &str) -> Result<Option<String>> {
    let Some(id) = id else {
        return Ok(None);
    };
    read_bound(&entry(service, id)?, url).map(Some)
}
fn read_bound(item: &keyring::Entry, url: &str) -> Result<String> {
    let value = item
        .get_password()
        .map_err(|_| anyhow!("无法读取系统凭据，请检查密钥库或恢复默认"))?;
    decode(&value, url)
}
fn write_bound(item: &keyring::Entry, url: &str, token: &str) -> Result<()> {
    item.set_password(&serde_json::to_string(&(url, token))?)
        .map_err(|_| anyhow!("无法保存访问令牌，请检查系统凭据库"))
}

pub fn primary(c: &Config) -> Result<Option<String>> {
    match std::env::var("ASR_API_KEY") {
        Ok(token) => Ok(Some(token)),
        Err(_) => stored(c),
    }
}

pub fn replace(
    c: &Config,
    token: &str,
    commit: impl FnOnce(Option<String>) -> Result<()>,
) -> Result<()> {
    replace_secret(ASR, &c.asr_base_url, &c.asr_credential, token, commit)
}
pub fn replace_llm(
    c: &Config,
    token: &str,
    commit: impl FnOnce(Option<String>) -> Result<()>,
) -> Result<()> {
    replace_secret(LLM, &c.llm_base_url, &c.llm_credential, token, commit)
}
fn replace_secret(
    service: &str,
    url: &str,
    old: &Option<String>,
    token: &str,
    commit: impl FnOnce(Option<String>) -> Result<()>,
) -> Result<()> {
    let new = if token.is_empty() {
        None
    } else {
        let id = uuid::Uuid::new_v4().to_string();
        write_bound(&entry(service, &id)?, url, token)?;
        Some(id)
    };
    let result = commit(new.clone());
    // A failed compare-and-replace leaves the previous credential intact.
    let discard = if result.is_ok() { old } else { &new };
    if let Some(id) = discard
        && let Ok(item) = entry(service, id)
        && item.delete_credential().is_err()
    {
        eprintln!("无法清理旧访问令牌，请检查系统凭据库");
    }
    result
}

#[test]
fn token_never_follows_endpoint_changes() {
    let value = r#"["https://example.com","test"]"#;
    assert_eq!(decode(value, "https://example.com").unwrap(), "test");
    assert!(decode(value, "https://example.org").is_err());
    assert!(decode(value, "https://example.com/other").is_err());
}

pub async fn refiner(cfg: &Config) -> Option<Refiner> {
    if !cfg.auto_polish
        || cfg.transcription_mode != lingnan_core::config::Mode::Standard
        || cfg.llm_model.trim().is_empty()
        || llm::endpoint(&cfg.llm_base_url).is_err()
    {
        return None;
    }
    Refiner::new(cfg, llm_key(cfg).await?)
}

pub async fn llm_key(cfg: &Config) -> Option<String> {
    let key = if let Some(value) = std::env::var_os("LLM_API_KEY") {
        value.into_string().ok()?
    } else {
        let id = cfg.llm_credential.clone()?;
        let url = cfg.llm_base_url.clone();
        // A locked Secret Service can wait for user interaction indefinitely.
        // Don't tie up the capture loop or Tokio shutdown.
        let (tx, rx) = tokio::sync::oneshot::channel();
        std::thread::Builder::new()
            .spawn(move || {
                let _ = tx.send(read_secret(LLM, Some(&id), &url).ok().flatten());
            })
            .ok()?;
        tokio::time::timeout(std::time::Duration::from_secs(3), rx)
            .await
            .ok()?
            .ok()??
    };
    llm::valid_key(&key).then_some(key)
}

#[test]
fn llm_keyring_roundtrip() {
    let item = keyring::Entry::new_with_credential(Box::<keyring::mock::MockCredential>::default());
    let url = "https://example.org";
    assert_ne!(ASR, LLM);
    write_bound(&item, url, "fixture").unwrap();
    assert!(read_bound(&item, url).is_ok_and(|v| v == "fixture"));
    assert!(read_bound(&item, "https://example.com").is_err());
    item.delete_credential().unwrap();
    assert!(read_bound(&item, url).is_err());
}

#[cfg(target_os = "linux")]
#[test]
#[ignore = "requires an isolated unlocked Secret Service"]
fn isolated_llm_secret_service() {
    let mut cfg = Config {
        llm_base_url: "https://example.org".into(),
        ..Default::default()
    };
    replace_llm(&cfg.clone(), "fixture", |id| {
        cfg.llm_credential = id;
        Ok(())
    })
    .unwrap();
    let id = cfg.llm_credential.as_deref();
    assert!(read_secret(LLM, id, &cfg.llm_base_url).is_ok_and(|v| v.as_deref() == Some("fixture")));
    assert!(read_secret(ASR, id, &cfg.llm_base_url).is_err());
    assert!(replace_llm(&cfg, "replacement", |_| Err(anyhow!("conflict"))).is_err());
    assert!(read_secret(LLM, id, &cfg.llm_base_url).is_ok_and(|v| v.as_deref() == Some("fixture")));
    replace_llm(&cfg, "", |new| {
        assert!(new.is_none());
        Ok(())
    })
    .unwrap();
    assert!(read_secret(LLM, id, &cfg.llm_base_url).is_err());
}
