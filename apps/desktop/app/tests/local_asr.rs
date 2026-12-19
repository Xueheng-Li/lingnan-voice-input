//! Exercise the real resident executable on its fixed port, isolated from the
//! user's network, ASR installation and terminal.
#![cfg(target_os = "linux")]

#[test]
#[ignore = "requires unprivileged user/network/PID namespaces, iproute2 and Python 3"]
fn resident_sigterm_and_parent_death_release_owned_port() {
    let result = std::process::Command::new("unshare")
        .args([
            "--user",
            "--map-root-user",
            "--net",
            "--pid",
            "--fork",
            "python3",
            "-c",
        ])
        .arg(
            r#"
import os, pathlib, pty, signal, socket, subprocess, sys, tempfile, time
from http.server import BaseHTTPRequestHandler, HTTPServer

subprocess.run(['ip', 'link', 'set', 'lo', 'up'], check=True)
root = pathlib.Path(tempfile.mkdtemp(dir=sys.argv[2]))
entry = root / 'server.py'
env = dict(os.environ, LINGNAN_LOCAL_ASR_DIR=str(root), XDG_STATE_HOME=str(root),
           XDG_CONFIG_HOME=str(root), DBUS_SESSION_BUS_ADDRESS='unix:path=/missing')
for key in ['DISPLAY', 'WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'ASR_JOBS_DIR', 'ASR_API_KEY']:
    env.pop(key, None)
master, slave = pty.openpty()
def client():
    return subprocess.Popen([sys.argv[1], '--endpoint', 'http://localhost:19527'],
                            stdin=slave, stdout=slave, stderr=slave, env=env)

for code, sig in [(503, signal.SIGTERM), (200, signal.SIGTERM), (200, signal.SIGKILL)]:
    entry.write_text('''
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.path == '/v1/models'
        self.send_response(CODE)
        self.end_headers()
        with open('probed', 'w') as f:
            print(os.getpid(), file=f)
HTTPServer(('127.0.0.1', 19527), Handler).serve_forever()
'''.replace('CODE', str(code)))
    proc = client()
    marker = root / 'probed'
    deadline = time.monotonic() + 10
    while not marker.exists() or not marker.stat().st_size:
        assert proc.poll() is None and time.monotonic() < deadline, 'service did not start'
        time.sleep(.02)
    pid = int(marker.read_text())
    proc.send_signal(sig)
    assert proc.wait(timeout=5) == (0 if sig == signal.SIGTERM else -sig)
    if sig == signal.SIGKILL:
        # We are PID 1 here, so the orphan is ours to reap.
        deadline = time.monotonic() + 3
        while not os.waitpid(pid, os.WNOHANG)[0]:
            assert time.monotonic() < deadline, 'orphan survived parent death'
            time.sleep(.02)
    else:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError('SIGTERM did not reap the child')
    with socket.socket() as probe:
        assert probe.connect_ex(('127.0.0.1', 19527)) != 0, 'port still listening'
    marker.unlink()

# Reuse an externally managed listener, even when it only binds IPv6.
entry.write_text("open('unexpected', 'w').close()")
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.server.probed = True
class V6Server(HTTPServer):
    address_family = socket.AF_INET6
for server, ip in [(HTTPServer, '127.0.0.1'), (V6Server, '::1')]:
    with server((ip, 19527), Handler) as external:
        external.timeout = 8
        proc = client()
        external.handle_request()
        assert external.probed
        proc.terminate()
        assert proc.wait(timeout=5) == 0
        assert not (root / 'unexpected').exists()
        socket.create_connection((ip, 19527), timeout=1).close()
"#,
        )
        .arg(env!("CARGO_BIN_EXE_lingnan-voice-desktop"))
        .arg(tempfile::tempdir().unwrap().path())
        .status()
        .unwrap();
    assert!(result.success());
}
