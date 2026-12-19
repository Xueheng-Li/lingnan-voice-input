use super::*;
use std::{
    io::{BufRead, BufReader, Write},
    net::{TcpListener, TcpStream},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

#[test]
fn only_default_local_http_endpoints() {
    assert!(default_endpoint(BASE));
    assert!(default_endpoint("http://LOCALHOST:19527/"));
    for url in [
        "https://example.org",
        "https://localhost:19527",
        "http://127.0.0.1:19528",
        "http://localhost:19527/proxy",
        "http://localhost:19527@example.org",
    ] {
        let config = Config {
            asr_base_url: url.into(),
            ..Default::default()
        };
        assert!(start(&config, watch::channel(IDLE.to_owned()).0).is_none());
    }
}

#[test]
fn directory_precedence_and_search_bound() -> io::Result<()> {
    // Give this test its own environment, without modifying the parallel runner.
    let Some(root) = env::var_os("VOICE2TEXT_ASR_TEST_ROOT").map(PathBuf::from) else {
        let tmp = tempfile::tempdir()?;
        let root = tmp.path();
        let result = Command::new(env::current_exe()?)
            .args([
                "--exact",
                "local_asr::tests::directory_precedence_and_search_bound",
            ])
            .env("VOICE2TEXT_ASR_TEST_ROOT", root)
            .env("HOME", root)
            .env("LOCALAPPDATA", root)
            .env("XDG_DATA_HOME", root)
            .env("XDG_STATE_HOME", root)
            .env("LINGNAN_LOCAL_ASR_DIR", root.join("override"))
            .status()?;
        assert!(result.success());
        return Ok(());
    };
    #[cfg(windows)]
    let (data, state) = ("LingnanVoiceInput", "LingnanVoiceInput");
    #[cfg(unix)]
    let (data, state) = ("Voice2Text", "lingnan-voice-input");
    assert_eq!(state_dir(), Some(root.join(state)));
    let bin = root.join("repo/apps/desktop/target/debug/bin");
    let exe = bin.join("voice");
    #[cfg(windows)]
    let configured = root.join("custom");
    #[cfg(unix)]
    let configured = PathBuf::from("~/custom");
    let resolve = || resolve_local_asr_dir(configured.to_str(), Some(&exe));
    let candidates = [
        root.join("override"),
        root.join("custom"),
        root.join(data).join("local-asr"),
        bin.join("services/local-asr"),
        bin.join("local-asr"),
        root.join("repo/services/local-asr"),
    ];
    for dir in &candidates {
        fs::create_dir_all(dir)?;
        fs::write(dir.join("server.py"), "")?;
    }
    // The sixth parent must not be considered.
    let outside = root.join("services/local-asr");
    fs::create_dir_all(&outside)?;
    fs::write(outside.join("server.py"), "")?;
    for dir in candidates {
        assert_eq!(resolve().as_ref(), Some(&dir));
        fs::remove_file(dir.join("server.py"))?;
    }
    assert_eq!(resolve(), None);
    Ok(())
}

#[test]
fn missing_service_directory_leaves_status_untouched() -> io::Result<()> {
    let addr = TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
    let (tx, status) = watch::channel(IDLE.to_owned());
    let (called, observed) = mpsc::channel();
    let service = Service::spawn(format!("http://{addr}"), tx, Duration::ZERO, move || {
        called.send(()).unwrap();
        None
    })?;
    observed.recv_timeout(Duration::from_secs(8)).unwrap();
    drop(service);
    assert_eq!(*status.borrow(), IDLE);
    Ok(())
}

#[test]
fn existing_listener_is_probed_and_left_alone() -> io::Result<()> {
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    let addr = listener.local_addr()?;
    let (tx, status) = watch::channel(IDLE.to_owned());
    let located = Arc::new(AtomicBool::new(false));
    let flag = located.clone();
    let service = Service::spawn(format!("http://{addr}"), tx, Duration::ZERO, move || {
        flag.store(true, Ordering::Relaxed);
        None
    })?;
    listener.set_nonblocking(true)?;
    let deadline = Instant::now() + Duration::from_secs(8);
    let mut stream = loop {
        match listener.accept() {
            Ok((stream, _)) => break stream,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(10))
            }
            Err(e) => return Err(e),
        }
    };
    stream.set_nonblocking(false)?;
    stream.set_read_timeout(Some(Duration::from_secs(2)))?;
    let mut line = String::new();
    BufReader::new(&stream).read_line(&mut line)?;
    assert!(line.starts_with("GET /v1/models "));
    stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")?;
    drop(service);
    assert!(!located.load(Ordering::Relaxed));
    assert_eq!(*status.borrow(), IDLE);
    assert!(TcpStream::connect(addr).is_ok());
    Ok(())
}

fn wait_for(status: &watch::Receiver<String>, expected: &str) {
    let until = Instant::now() + Duration::from_secs(12);
    while status.borrow().as_str() != expected {
        assert!(
            Instant::now() < until,
            "expected {expected}, got {:?}",
            status.borrow()
        );
        thread::sleep(Duration::from_millis(10));
    }
}

fn mock(
    root: &Path,
    script: &str,
    timeout: Duration,
) -> io::Result<(Service, watch::Receiver<String>, std::net::SocketAddr)> {
    let addr = TcpListener::bind(("127.0.0.1", 0))?.local_addr()?;
    let dir = root.join("service");
    let state = root.join("state");
    fs::create_dir_all(&dir)?;
    fs::write(
        dir.join("server.py"),
        script.replace("PORT", &addr.port().to_string()),
    )?;
    let (tx, status) = watch::channel(IDLE.to_owned());
    let service = Service::spawn(format!("http://{addr}"), tx, timeout, move || {
        Some((dir, Some(state)))
    })?;
    Ok((service, status, addr))
}

#[test]
fn starts_server_and_reaps_on_drop() -> io::Result<()> {
    let tmp = tempfile::tempdir()?;
    let root = tmp.path();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let bin = root.join("service/.venv/bin");
        fs::create_dir_all(&bin)?;
        fs::write(
            bin.join("python"),
            "#!/bin/sh\necho venv-selected\nexec python3 \"$@\"\n",
        )?;
        fs::set_permissions(bin.join("python"), fs::Permissions::from_mode(0o700))?;
    }
    let (service, status, addr) = mock(
        root,
        r#"
from http.server import BaseHTTPRequestHandler, HTTPServer
import os, sys
assert sys.argv == ['server.py']
assert all(key not in os.environ for key in ('ASR_API_KEY', 'ASR_FALLBACK_API_KEY', 'LLM_API_KEY'))
print(os.getpid())
print(os.environ['ASR_JOBS_DIR'], file=sys.stderr)
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200 if self.path == '/v1/models' else 404)
        self.end_headers()
HTTPServer(('127.0.0.1', PORT), Handler).serve_forever()
"#,
        Duration::from_secs(10),
    )?;
    wait_for(&status, STARTING);
    wait_for(&status, IDLE);
    assert!(TcpStream::connect(addr).is_ok());
    let log = root.join("state/local-asr.log");
    let output = fs::read_to_string(&log)?;
    assert!(output.contains("GET /v1/models"));
    assert!(!root.join("service/jobs").exists());
    let jobs = env::var_os("ASR_JOBS_DIR")
        .filter(|s| !s.is_empty())
        .map(std::path::absolute)
        .transpose()?
        .unwrap_or_else(|| root.join("state/jobs"));
    assert!(output.contains(jobs.to_string_lossy().as_ref()));
    drop(service);
    assert!(TcpStream::connect(addr).is_err());
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::fs::PermissionsExt;
        assert!(output.contains("venv-selected"));
        assert_eq!(fs::metadata(log)?.permissions().mode() & 0o077, 0);
        let pid = output
            .lines()
            .find_map(|line| line.parse::<u32>().ok())
            .unwrap();
        assert!(!Path::new("/proc").join(pid.to_string()).exists());
    }
    Ok(())
}

#[test]
fn early_exit_and_timeout_report_failure() -> io::Result<()> {
    for (script, timeout) in [
        ("raise SystemExit(2)", Duration::from_secs(30)),
        ("import time; time.sleep(60)", Duration::from_millis(100)),
    ] {
        let temp = tempfile::tempdir()?;
        let (service, status, _) = mock(temp.path(), script, timeout)?;
        wait_for(&status, FAILED);
        drop(service);
    }
    Ok(())
}

#[test]
fn shutdown_during_start_and_recording_status_is_preserved() -> io::Result<()> {
    let temp = tempfile::tempdir()?;
    let (service, status, _) = mock(
        temp.path(),
        "import time; time.sleep(60)",
        Duration::from_secs(300),
    )?;
    wait_for(&status, STARTING);
    let now = Instant::now();
    drop(service);
    assert!(now.elapsed() < Duration::from_secs(5));
    let (tx, status) = watch::channel("录音中".to_string());
    transition(&tx, STARTING, IDLE);
    transition(&tx, IDLE, FAILED);
    assert_eq!(*status.borrow(), "录音中");
    Ok(())
}
