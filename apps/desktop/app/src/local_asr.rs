//! Resident-only local service. The worker owns the child from spawn through wait.
//! An existing listener never gives us ownership of a process.
use lingnan_core::{
    asr::Asr,
    config::{Config, local_asr_override, resolve_local_asr_dir},
};
use std::{
    env, fs, io,
    io::Write,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::mpsc::{self, Receiver, RecvTimeoutError},
    thread,
    time::{Duration, Instant},
};
use tokio::sync::watch;

#[cfg(test)]
mod tests;

const BASE: &str = "http://127.0.0.1:19527";
const IDLE: &str = "待命";
const STARTING: &str = "正在启动本地识别服务…";
const FAILED: &str = "本地识别服务未就绪，请检查 local-asr.log";
const POLL: Duration = Duration::from_millis(500);

pub struct Service {
    stop: mpsc::Sender<()>,
    worker: Option<thread::JoinHandle<()>>,
}

impl Drop for Service {
    fn drop(&mut self) {
        let _ = self.stop.send(());
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn default_endpoint(url: &str) -> bool {
    let url = url.trim().trim_end_matches('/');
    url.eq_ignore_ascii_case(BASE) || url.eq_ignore_ascii_case("http://localhost:19527")
}

pub fn start(config: &Config, status: watch::Sender<String>) -> Option<Service> {
    if !default_endpoint(&config.asr_base_url) {
        return None;
    }
    let configured = config.local_asr_dir.clone();
    let address = config
        .asr_base_url
        .trim()
        .trim_end_matches('/')
        .to_ascii_lowercase();
    let feedback = status.clone();
    Service::spawn(address, status, Duration::from_secs(300), move || {
        let exe = env::current_exe().ok();
        let dir = resolve_local_asr_dir(configured.as_deref(), exe.as_deref());
        if dir.is_none() && local_asr_override(configured.as_deref()).is_some() {
            transition(
                &feedback,
                IDLE,
                "本地 ASR 目录无效，请检查绝对路径和 server.py",
            );
        }
        dir.map(|dir| (dir, state_dir()))
    })
    .ok()
}

fn state_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    let root = env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|p| p.join("LingnanVoiceInput"));
    #[cfg(unix)]
    let root = env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| {
            env::home_dir()
                .filter(|p| p.is_absolute())
                .map(|p| p.join(".local/state"))
        })
        .map(|p| p.join("lingnan-voice-input"));
    root
}

// Don't overwrite ongoing dictation, meeting or credential messages.
fn transition(status: &watch::Sender<String>, from: &str, to: &str) {
    status.send_if_modified(|current| {
        if current != from {
            return false;
        }
        to.clone_into(current);
        true
    });
}

impl Service {
    fn spawn(
        url: String,
        status: watch::Sender<String>,
        timeout: Duration,
        locate: impl FnOnce() -> Option<(PathBuf, Option<PathBuf>)> + Send + 'static,
    ) -> io::Result<Self> {
        let (stop, rx) = mpsc::channel();
        let worker = thread::Builder::new()
            .name("local-asr".into())
            .spawn(move || {
                let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                else {
                    return;
                };
                let ipv4 = url.replace("://localhost:", "://127.0.0.1:");
                let Ok(api) = Asr::new(&ipv4, None) else {
                    return;
                };
                let probe = |limit| runtime.block_on(api.models_status(limit));
                // Even an unhealthy or slow listener already occupies this port.
                // Windows may take several SYN retries to report ConnectionRefused.
                let initial = if cfg!(windows) {
                    Duration::from_secs(4)
                } else {
                    POLL
                };
                if !matches!(probe(initial), Err(e) if e.is_connect() && !e.is_timeout()) {
                    return;
                }
                if ipv4 != url {
                    // server.py binds IPv4. A separately managed localhost
                    // service may instead be listening on IPv6 only.
                    let Ok(v6) = Asr::new(&url.replace("://localhost:", "://[::1]:"), None) else { return };
                    if !matches!(runtime.block_on(v6.models_status(initial)), Err(e) if e.is_connect() && !e.is_timeout()) {
                        return;
                    }
                }
                let Some((dir, state)) = locate() else { return };
                if rx.try_recv().is_ok() {
                    return;
                }
                let Some((state, mut log)) =
                    state.and_then(|state| open_log(&state).ok().map(|log| (state, log)))
                else {
                    transition(&status, IDLE, "无法打开本地识别服务日志，请检查目录权限");
                    return;
                };
                // Linux can have multiple residents. Protect the model-loading
                // interval before uvicorn opens its socket. Windows uses Instance.
                #[cfg(target_os = "linux")]
                if let Err(fs::TryLockError::WouldBlock) = log.try_lock() {
                    return;
                }
                transition(&status, IDLE, STARTING);
                let result = launch(&dir, &state, &log).and_then(|mut process| {
                    monitor(&mut process.0, &rx, &status, timeout, || {
                        matches!(probe(POLL), Ok(200))
                    })
                });
                if let Err(error) = result {
                    let _ = writeln!(log, "Local ASR: {error}");
                    transition(&status, STARTING, FAILED);
                }
            })?;
        Ok(Self {
            stop,
            worker: Some(worker),
        })
    }
}

fn monitor(
    child: &mut Child,
    stop: &Receiver<()>,
    status: &watch::Sender<String>,
    timeout: Duration,
    probe: impl Fn() -> bool,
) -> io::Result<()> {
    let started = Instant::now();
    let mut ready = false;
    loop {
        if let Some(exit) = child.try_wait()? {
            if ready {
                transition(status, IDLE, FAILED);
            }
            return Err(io::Error::other(format!("server.py exited with {exit}")));
        }
        if !ready {
            if probe() {
                transition(status, STARTING, IDLE);
                ready = true;
            } else if started.elapsed() >= timeout {
                return Err(io::ErrorKind::TimedOut.into());
            }
        }
        if stop.recv_timeout(POLL) != Err(RecvTimeoutError::Timeout) {
            return Ok(());
        }
    }
}

fn private_dir(path: &Path) -> io::Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.recursive(true).create(path)
}

fn open_log(state: &Path) -> io::Result<fs::File> {
    private_dir(state)?;
    let mut options = fs::OpenOptions::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options
        .create(true)
        .append(true)
        .open(state.join("local-asr.log"))
}

fn launch(dir: &Path, state: &Path, log: &fs::File) -> io::Result<Process> {
    let dir = fs::canonicalize(dir)?;
    let jobs = match env::var_os("ASR_JOBS_DIR").filter(|v| !v.is_empty()) {
        Some(path) => std::path::absolute(path)?,
        None => {
            let jobs = state.join("jobs");
            private_dir(&jobs)?;
            jobs
        }
    };
    #[cfg(windows)]
    let candidates = {
        // Do not let the Windows executable search choose a python.exe
        // adjacent to a portable client in Downloads.
        let path = env::var_os("PATH").unwrap_or_default();
        let find = |name: &str| {
            env::split_paths(&path)
                .filter(|p| p.is_absolute())
                .map(|p| p.join(name))
                .find(|p| p.is_file())
        };
        [
            Some(dir.join(".venv/Scripts/python.exe")),
            find("python.exe"),
            find("py.exe"),
        ]
        .into_iter()
        .flatten()
    };
    #[cfg(unix)]
    let candidates = [dir.join(".venv/bin/python"), "python3".into()];
    for program in candidates {
        let mut command = Command::new(&program);
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            // Attach the launcher to its job before it can create grandchildren.
            use windows_sys::Win32::System::Threading::CREATE_SUSPENDED;
            command.creation_flags(0x08000000 | CREATE_SUSPENDED); // CREATE_NO_WINDOW
            if program.ends_with("py.exe") {
                command.arg("-3");
            }
        }
        command
            .current_dir(&dir)
            .arg("server.py")
            .env("ASR_JOBS_DIR", &jobs)
            .env("PYTHONUNBUFFERED", "1")
            .env("PYTHONDONTWRITEBYTECODE", "1")
            .env_remove("ASR_API_KEY")
            .env_remove("ASR_FALLBACK_API_KEY")
            .env_remove("LLM_API_KEY")
            .stdin(Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log.try_clone()?);
        match Process::spawn(&mut command) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            result => return result,
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        "Python interpreter not found",
    ))
}

struct Process(Child, #[cfg(windows)] job::Job);

impl Process {
    fn spawn(command: &mut Command) -> io::Result<Self> {
        #[cfg(target_os = "linux")]
        lingnan_platform::linux::kill_on_parent_exit(command);
        #[cfg(windows)]
        let job = job::Job::new()?;
        let process = Self(
            command.spawn()?,
            #[cfg(windows)]
            job,
        );
        #[cfg(windows)]
        process.1.assign(&process.0)?;
        Ok(process)
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        #[cfg(target_os = "linux")]
        if lingnan_platform::linux::terminate_child(&mut self.0).is_ok() {
            for _ in 0..40 {
                if matches!(self.0.try_wait(), Ok(Some(_))) {
                    return;
                }
                thread::sleep(Duration::from_millis(50));
            }
        }
        #[cfg(windows)]
        self.1.terminate();
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

// Windows venv redirectors and py.exe can launch another Python process.
// Scope cleanup to a private, unnamed job, never a port owner or image name.
#[cfg(windows)]
mod job {
    use std::{
        io,
        os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
        process::Child,
    };
    use windows_sys::Win32::System::JobObjects::*;

    pub struct Job(OwnedHandle);
    impl Job {
        pub fn new() -> io::Result<Self> {
            // SAFETY: both parameters are optional; own the returned handle exactly once.
            unsafe {
                let handle = CreateJobObjectW(std::ptr::null(), std::ptr::null());
                if handle.is_null() {
                    return Err(io::Error::last_os_error());
                }
                let job = Self(OwnedHandle::from_raw_handle(handle));
                let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
                limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                // Configure the private, non-inheritable job before spawning
                // any child. This also covers exit paths that skip Rust Drop.
                if SetInformationJobObject(
                    handle,
                    JobObjectExtendedLimitInformation,
                    std::ptr::from_ref(&limits).cast(),
                    size_of_val(&limits) as u32,
                ) == 0
                {
                    return Err(io::Error::last_os_error());
                }
                Ok(job)
            }
        }
        pub fn assign(&self, child: &Child) -> io::Result<()> {
            use std::os::windows::process::ChildExt;
            use windows_sys::Win32::System::Threading::ResumeThread;
            // SAFETY: both handles remain live for this call.
            if unsafe { AssignProcessToJobObject(self.0.as_raw_handle(), child.as_raw_handle()) }
                == 0
            {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: this is the primary thread of our CREATE_SUSPENDED child.
            if unsafe { ResumeThread(child.main_thread_handle().as_raw_handle()) } == u32::MAX {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }
        pub fn terminate(&self) {
            // SAFETY: the job is private to this launch. No console is attached.
            unsafe {
                TerminateJobObject(self.0.as_raw_handle(), 1);
            }
        }
    }

    #[test]
    fn private_job_kills_children_on_last_handle_close() -> io::Result<()> {
        let job = Job::new()?;
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        // SAFETY: job is live and limits is the exact buffer for this info class.
        let ok = unsafe {
            QueryInformationJobObject(
                job.0.as_raw_handle(),
                JobObjectExtendedLimitInformation,
                std::ptr::from_mut(&mut limits).cast(),
                size_of_val(&limits) as u32,
                std::ptr::null_mut(),
            )
        };
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        assert_ne!(
            limits.BasicLimitInformation.LimitFlags & JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            0
        );
        Ok(())
    }
}
