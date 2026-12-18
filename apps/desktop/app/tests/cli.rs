use std::{
    io::{Read, Write},
    net::TcpListener,
    process::Command,
};
fn client() -> Command {
    Command::new(env!("CARGO_BIN_EXE_lingnan-voice-desktop"))
}
#[test]
fn offline_checks() {
    for flag in ["--self-check", "--dry-run"] {
        let out = client()
            .arg(flag)
            .env_remove("SILERO_MODEL")
            .output()
            .unwrap();
        assert!(out.status.success());
        assert!(String::from_utf8_lossy(&out.stdout).contains("16000 Hz mono PCM16"));
    }
}
#[test]
fn file_to_local_endpoint() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("input.wav");
    std::fs::write(&path, lingnan_core::audio::wav(&[0.1; 16000]).unwrap()).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        let mut request = Vec::new();
        loop {
            let mut buf = [0; 8192];
            let n = socket.read(&mut buf).unwrap();
            assert!(n > 0);
            request.extend_from_slice(&buf[..n]);
            if request.ends_with(b"--\r\n") && request.windows(4).any(|s| s == b"RIFF") {
                break;
            }
        }
        let body = r#"{"text":"嗯，设设计。"}"#;
        write!(
            socket,
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        )
        .unwrap()
    });
    let out = client()
        .env_remove("ASR_API_KEY")
        .env_remove("SILERO_MODEL")
        .arg("--wav")
        .arg(path)
        .arg("--endpoint")
        .arg(format!("http://{addr}"))
        .output()
        .unwrap();
    assert!(out.status.success());
    assert_eq!(String::from_utf8(out.stdout).unwrap().trim(), "设计。");
    server.join().unwrap();
}
