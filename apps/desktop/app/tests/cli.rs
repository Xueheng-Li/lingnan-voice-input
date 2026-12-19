use std::{
    io::{Read, Write},
    net::TcpListener,
    process::Command,
};
fn client() -> Command {
    Command::new(env!("CARGO_BIN_EXE_lingnan-voice-desktop"))
}
#[test]
fn help_describes_options_for_this_platform() {
    let out = client().arg("--help").output().unwrap();
    assert!(out.status.success());
    let help = String::from_utf8(out.stdout).unwrap();
    for (flag, description) in [
        ("--config", "JSON 配置文件"),
        ("--meeting-wav", "导出纪要"),
        ("--self-check", "离线检查"),
        ("--list-devices", "输入设备"),
        ("--license", "MIT"),
        ("--endpoint", "主服务地址"),
    ] {
        assert!(
            help.lines()
                .any(|l| l.trim_start().starts_with(flag) && l.contains(description)),
            "{help}"
        );
    }
    assert_eq!(help.contains("--terminal"), cfg!(windows));
    let license = client().arg("--license").output().unwrap();
    assert!(license.status.success());
    assert_eq!(license.stdout, include_bytes!("../../../../LICENSE"));
}

#[test]
fn offline_checks() {
    for flag in ["--self-check", "--dry-run"] {
        let out = client()
            .arg(flag)
            .env_remove("SILERO_MODEL")
            .env_remove("ORT_DYLIB_PATH")
            .output()
            .unwrap();
        assert!(out.status.success());
        assert!(String::from_utf8_lossy(&out.stdout).contains("16000 Hz mono PCM16"));
        assert!(out.stderr.is_empty(), "{:?}", out.stderr);
    }
}
#[test]
fn file_to_local_endpoint() {
    for reason in ["eos", "deadline", "cancelled", "max_tokens"] {
        check_file(reason)
    }
}
fn check_file(reason: &'static str) {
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
        let body = format!(r#"{{"text":"嗯，设设计。","stopped":"{reason}"}}"#);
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
    if reason == "eos" {
        assert!(out.status.success());
        assert_eq!(String::from_utf8(out.stdout).unwrap().trim(), "设计。");
    } else {
        assert!(!out.status.success());
        assert!(out.stdout.is_empty());
        assert!(String::from_utf8_lossy(&out.stderr).contains("残稿"))
    }
    server.join().unwrap();
}

#[cfg(target_os = "linux")]
fn bounded(cmd: &mut Command) -> std::process::Output {
    use std::{
        process::Stdio,
        time::{Duration, Instant},
    };
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let start = Instant::now();
    while child.try_wait().unwrap().is_none() {
        if start.elapsed() > Duration::from_secs(3) {
            let _ = child.kill();
            let _ = child.wait();
            panic!("child hung")
        }
        std::thread::sleep(Duration::from_millis(10))
    }
    child.wait_with_output().unwrap()
}
#[cfg(target_os = "linux")]
#[test]
fn exits_without_controls() {
    for wayland in [false, true] {
        let mut cmd = client();
        cmd.env_remove("DISPLAY")
            .env_remove("WAYLAND_DISPLAY")
            .env_remove("XDG_SESSION_TYPE")
            .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/missing");
        if wayland {
            cmd.env("WAYLAND_DISPLAY", "wayland-no-session");
        }
        let out = bounded(&mut cmd);
        assert!(!out.status.success());
        assert!(String::from_utf8_lossy(&out.stderr).contains("无法控制听写或查看结果"))
    }
}
#[cfg(target_os = "linux")]
#[test]
#[ignore = "requires SILERO_MODEL and ORT_DYLIB_PATH, optionally ORT_OLD_DYLIB_PATH"]
fn invalid_runtime_cannot_deadlock() {
    let good = std::env::var_os("ORT_DYLIB_PATH").unwrap();
    let mut bad = vec![
        "/missing".into(),
        std::fs::canonicalize("/proc/self/exe")
            .unwrap()
            .into_os_string(),
    ];
    if let Ok(lib) = std::env::var("ORT_OLD_DYLIB_PATH") {
        bad.push(lib.into())
    }
    if std::path::Path::new("/lib/x86_64-linux-gnu/libc.so.6").exists() {
        bad.push("/lib/x86_64-linux-gnu/libc.so.6".into())
    }
    for lib in bad.into_iter().chain([good.clone()]) {
        let out = bounded(client().arg("--self-check").env("ORT_DYLIB_PATH", &lib));
        assert!(out.status.success());
        assert_eq!(
            String::from_utf8_lossy(&out.stderr).contains("未加载 Silero，本次按音量切段"),
            lib != good
        )
    }
}

#[test]
fn timed_mode_needs_explicit_delivery_before_start() {
    let out = client()
        .args(["--listen", "--seconds", "1"])
        .output()
        .unwrap();
    assert!(!out.status.success() && out.stdout.is_empty());
    assert!(String::from_utf8_lossy(&out.stderr).contains("--stdout"));
}

#[test]
fn noise_floor_never_reaches_http() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("noise.wav");
    // Gate 5 fixture distribution: uniform integer PCM16 in [-180,180].
    let mut rng = 42u32;
    let samples: Vec<_> = (0..90000)
        .map(|_| {
            rng = rng.wrapping_mul(1664525).wrapping_add(1013904223);
            ((rng % 361) as f32 - 180.) / 32768.
        })
        .collect();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let check = |data: &[f32]| {
        let n = data.len();
        std::fs::write(&path, lingnan_core::audio::wav(data).unwrap()).unwrap();
        let out = client()
            .env_remove("SILERO_MODEL")
            .env_remove("ORT_DYLIB_PATH")
            .env_remove("ASR_API_KEY")
            .args(["--endpoint", &url, "--wav"])
            .arg(&path)
            .output()
            .unwrap();
        assert!(
            matches!(listener.accept(),Err(e) if e.kind() == std::io::ErrorKind::WouldBlock),
            "unexpected connection at {n} samples"
        );
        assert!(out.status.success(), "{n} samples");
        assert!(
            String::from_utf8_lossy(&out.stdout).trim().is_empty(),
            "{n} samples"
        );
    };
    for n in [80000, 81536, 81537, 81600, 81919, 81920, 90000] {
        check(&samples[..n]);
    }
    // The last two correlated samples must not convert a steady noise
    // floor into speech when digital silence completes the 32nd frame.
    let mut padded: Vec<_> = samples[..31 * 512].iter().map(|v| v * 2.5).collect();
    padded.extend([-54. / 32768., -99. / 32768.]);
    padded.resize(32 * 512, 0.);
    check(&padded);
}

#[test]
fn help_survives_redirected_stdout() {
    let out = client().arg("--help").output().unwrap();
    assert!(out.status.success());
    let help = String::from_utf8(out.stdout).unwrap();
    for token in [
        "Voice2Text",
        "--self-check",
        "--list-devices",
        "--wav",
        "--stdout",
    ] {
        assert!(help.contains(token))
    }
}

#[test]
fn meeting_cli_requires_explicit_file_input() {
    for args in [
        vec!["--meeting-system-wav", "s.wav"],
        vec!["--meeting-wav", "a.wav", "--dry-run"],
        vec!["--meeting-wav", "a.wav", "--listen"],
        vec!["--meeting-wav", "a.wav", "--wav", "b.wav"],
    ] {
        assert_eq!(client().args(args).output().unwrap().status.code(), Some(2));
    }
}

#[test]
fn meeting_cli_uses_hotwords_and_optional_minutes() -> anyhow::Result<()> {
    use serde_json::json;
    for with_llm in [false, true] {
        let dir = tempfile::tempdir()?;
        let input = dir.path().join("input.wav");
        let system = dir.path().join("system.wav");
        std::fs::write(&input, lingnan_core::audio::wav(&[0.5; 16000])?)?;
        std::fs::write(&system, lingnan_core::audio::wav(&[-0.5; 16000])?)?;
        let listener = TcpListener::bind("127.0.0.1:0")?;
        let base = format!("http://{}", listener.local_addr()?);
        let config = dir.path().join("config.json");
        std::fs::write(
            &config,
            json!({
                "asrBaseURL":base,"asrModel":"speech-test","hotwordRawText":"岭南学院",
                "llmBaseURL":format!("{base}/v1/chat/completions"),"llmModel":"minutes-test",
                "aiRefineEnabled":false
            })
            .to_string(),
        )?;
        let server = std::thread::spawn(move || {
            use std::io::{BufRead, BufReader};
            for i in 0..=usize::from(with_llm) {
                let (mut socket, _) = listener.accept().unwrap();
                let mut reader = BufReader::new(&socket);
                let head = reader
                    .by_ref()
                    .lines()
                    .map(Result::unwrap)
                    .take_while(|l| !l.is_empty())
                    .collect::<Vec<_>>()
                    .join("\n")
                    .to_ascii_lowercase();
                let n = head
                    .lines()
                    .find_map(|line| line.strip_prefix("content-length: ")?.parse::<usize>().ok())
                    .unwrap();
                let mut data = vec![0; n];
                reader.read_exact(&mut data).unwrap();
                let text = String::from_utf8_lossy(&data);
                let result=if i==0 {
                    assert!(head.starts_with("post /v1/audio/transcriptions "));
                    assert!(!head.contains("authorization:"));
                    assert!(text.contains("speech-test") && text.contains("岭南学院"));
                    json!({"text":"周五开会。"})
                } else {
                    assert!(head.starts_with("post /v1/chat/completions "));
                    assert!(head.contains("authorization: bearer fixture"));
                    assert!(text.contains("minutes-test") && text.contains("周五开会。"));
                    json!({"choices":[{"message":{"content":json!({"overview":"例会安排"}).to_string()}}]})
                }.to_string();
                write!(
                    socket,
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{result}",
                    result.len()
                )
                .unwrap();
            }
        });
        let mut cmd = client();
        cmd.env("XDG_DATA_HOME", dir.path())
            .env("LOCALAPPDATA", dir.path())
            .env_remove("ASR_API_KEY")
            .env_remove("LLM_API_KEY")
            .arg("--config")
            .arg(config)
            .arg("--meeting-wav")
            .arg(&input)
            .arg("--meeting-system-wav")
            .arg(&system);
        if with_llm {
            cmd.env("LLM_API_KEY", "fixture");
        }
        let out = cmd.output()?;
        assert!(out.status.success());
        let path = std::path::PathBuf::from(String::from_utf8(out.stdout)?.trim());
        assert!(path.starts_with(dir.path().join("Voice2Text/meetings")));
        let md = std::fs::read_to_string(&path)?;
        assert!(md.contains("[00:00 - 00:01] 周五开会。"));
        assert_eq!(md.contains("例会安排"), with_llm);
        assert_eq!(md.contains("## 会议摘要"), with_llm);
        assert!(!md.contains("fixture"));
        let wav = std::fs::read(path.with_file_name("recording.wav"))?;
        assert!(wav[44..].iter().all(|&b| b == 0));
        server.join().unwrap();
    }
    Ok(())
}
