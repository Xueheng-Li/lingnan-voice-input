//! The config contains only a random reference. Bind each credential to the
//! exact endpoint so a config edit or --endpoint can never redirect a token.
use anyhow::{Result, anyhow, ensure};
use lingnan_core::config::Config;

fn entry(id: &str) -> Result<keyring::Entry> {
    let id = uuid::Uuid::parse_str(id)?;
    keyring::Entry::new("Voice2Text.ASR", &id.to_string()).map_err(|_| anyhow!("系统凭据库不可用"))
}

fn decode(value: &str, endpoint: &str) -> Result<String> {
    let (bound, token): (String, String) =
        serde_json::from_str(value).map_err(|_| anyhow!("访问令牌格式无效"))?;
    ensure!(endpoint == bound, "地址已改变，请重新设置访问令牌");
    Ok(token)
}

pub fn stored(c: &Config) -> Result<Option<String>> {
    let Some(id) = &c.asr_credential else {
        return Ok(None);
    };
    let value = entry(id)?
        .get_password()
        .map_err(|_| anyhow!("无法读取系统凭据，请检查密钥库或恢复默认"))?;
    decode(&value, &c.asr_base_url).map(Some)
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
    let new = if token.is_empty() {
        None
    } else {
        let id = uuid::Uuid::new_v4().to_string();
        entry(&id)?
            .set_password(&serde_json::to_string(&(&c.asr_base_url, token))?)
            .map_err(|_| anyhow!("无法保存访问令牌，请检查系统凭据库"))?;
        Some(id)
    };
    let result = commit(new.clone());
    // A failed compare-and-replace leaves the previous credential intact.
    let discard = if result.is_ok() {
        &c.asr_credential
    } else {
        &new
    };
    if let Some(id) = discard
        && let Ok(item) = entry(id)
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
