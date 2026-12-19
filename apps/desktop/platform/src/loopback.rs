//! Optional meeting audio. Start independently of the microphone and keep
//! recording the microphone if startup fails or the monitor disappears.

use anyhow::{Context, Result, bail};
use std::{
    sync::mpsc::{self, Receiver, Sender},
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

pub struct LoopbackCapture;

pub struct LoopbackHandle {
    source: String,
    stop: Sender<()>,
    samples: Receiver<Vec<i16>>,
    worker: JoinHandle<()>,
}

type Ready = Sender<Result<String>>;

impl LoopbackCapture {
    /// Call off the UI thread. A missing or unresponsive backend returns an
    /// error within two seconds so the caller can stay in microphone-only mode.
    pub fn start() -> Result<LoopbackHandle> {
        Self::launch(backend::run)
    }

    fn launch(
        run: impl FnOnce(&Ready, &Receiver<()>) -> Result<Vec<i16>> + Send + 'static,
    ) -> Result<LoopbackHandle> {
        let (ready, started) = mpsc::channel();
        let (stop, stopping) = mpsc::channel();
        let (done, samples) = mpsc::channel();
        let worker = thread::Builder::new()
            .name("loopback".into())
            .spawn(move || match run(&ready, &stopping) {
                Ok(pcm) => {
                    let _ = done.send(pcm);
                }
                Err(error) => {
                    let _ = ready.send(Err(error));
                }
            })?;
        let source = started
            .recv_timeout(Duration::from_secs(2))
            .context("系统声音内录启动超时或中断，可继续仅录麦克风")??;
        Ok(LoopbackHandle {
            source,
            stop,
            samples,
            worker,
        })
    }
}

impl LoopbackHandle {
    /// A silent output device can still be active.
    pub fn is_active(&self) -> bool {
        !self.worker.is_finished()
    }

    pub fn source_name(&self) -> &str {
        &self.source
    }

    /// Return the available 16 kHz mono PCM16 track, possibly empty.
    /// Dropping the handle also stops the worker via channel disconnection.
    pub fn stop(self) -> Vec<i16> {
        let _ = self.stop.send(());
        self.samples
            .recv_timeout(Duration::from_millis(500))
            .unwrap_or_default()
    }
}

#[cfg(target_os = "linux")]
mod backend {
    use super::*;
    use rustix::{
        fs::{OFlags, fcntl_setfl},
        process::{Pid, Signal, kill_process},
    };
    use std::{
        io::{ErrorKind, Read},
        process::{Child, Command, Stdio},
    };

    pub(super) fn run(ready: &Ready, stop: &Receiver<()>) -> Result<Vec<i16>> {
        // Let the session manager resolve the default sink atomically. Never
        // fall back to a default *input*, which could duplicate the microphone.
        let mut pipewire = Command::new("pw-record");
        pipewire.args([
            "--raw",
            "--rate=16000",
            "--channels=1",
            "--format=s16",
            "--latency=20ms",
            "--properties={ stream.capture.sink = true node.dont-fallback = true }",
            "-",
        ]);
        let mut pulse = Command::new("parec");
        pulse.args([
            "--raw",
            "--rate=16000",
            "--channels=1",
            "--format=s16le",
            "--latency-msec=20",
            "--device=@DEFAULT_MONITOR@",
        ]);
        let mut errors = Vec::new();
        for (name, mut command) in [("PipeWire", pipewire), ("PulseAudio", pulse)] {
            match record(&mut command, name, ready, stop) {
                Ok(pcm) => return Ok(pcm),
                Err(e) => errors.push(format!("{name}: {e}")),
            }
        }
        bail!(
            "默认输出内录不可用，可继续仅录麦克风（{}）",
            errors.join("，")
        )
    }

    struct Recorder(Child);

    impl Drop for Recorder {
        fn drop(&mut self) {
            // Always reap, including on a failed probe or a dropped handle.
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    pub(super) fn record(
        command: &mut Command,
        name: &str,
        ready: &Ready,
        stop: &Receiver<()>,
    ) -> Result<Vec<i16>> {
        let mut recorder = Recorder(
            command
                .env_remove("LLM_API_KEY")
                .env_remove("ASR_API_KEY")
                .env_remove("ASR_FALLBACK_API_KEY")
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .stdout(Stdio::piped())
                .spawn()?,
        );
        let mut pipe = recorder.0.stdout.take().context("无法读取录音进程")?;
        fcntl_setfl(&pipe, OFlags::NONBLOCK)?;
        let started = Instant::now();
        let mut stopping = None;
        let mut pcm = Vec::new();
        let mut buf = [0u8; 4096];
        let mut carry = 0;
        loop {
            if stopping.is_none() && !matches!(stop.try_recv(), Err(mpsc::TryRecvError::Empty)) {
                let _ = kill_process(Pid::from_child(&recorder.0), Signal::TERM);
                stopping = Some(Instant::now());
            }
            if stopping.is_some_and(|at| at.elapsed() > Duration::from_millis(100)) {
                break;
            }
            if pcm.is_empty() && started.elapsed() > Duration::from_millis(750) {
                bail!("等待内录数据超时");
            }
            let n = match pipe.read(&mut buf[carry..]) {
                Ok(0) => break,
                Ok(n) => n + carry,
                Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(5));
                    continue;
                }
                Err(_) => break,
            };
            if pcm.is_empty() && n >= 2 && ready.send(Ok(format!("{name} 默认输出"))).is_err() {
                break;
            }
            // Pipe reads may split a little-endian sample across two calls.
            let (pairs, tail) = buf[..n].as_chunks::<2>();
            pcm.extend(pairs.iter().copied().map(i16::from_le_bytes));
            carry = tail.len();
            if carry != 0 {
                buf[0] = buf[n - 1];
            }
        }
        if pcm.is_empty() && stopping.is_none() {
            bail!("录音进程未输出 PCM");
        }
        Ok(pcm)
    }
}

#[cfg(any(windows, test))]
mod mix {
    use super::*;
    use cpal::{FromSample, SizedSample};
    use lingnan_core::audio::{RATE, Resampler};

    pub(super) struct Track {
        resampler: Resampler,
        channels: usize,
        pcm: Vec<i16>,
    }

    fn pcm16(sample: f32) -> i16 {
        (sample * 32768.).round() as i16
    }

    impl Track {
        pub(super) fn new(rate: u32, channels: u16) -> Result<Self> {
            anyhow::ensure!(channels > 0, "输出设备声道数无效");
            Ok(Self {
                resampler: Resampler::new(rate, 1)?,
                channels: channels.into(),
                pcm: Vec::new(),
            })
        }

        pub(super) fn push<T: SizedSample>(&mut self, data: &[T], elapsed: Duration) -> Result<()>
        where
            f32: FromSample<T>,
        {
            let mono: Vec<_> = data
                .chunks_exact(self.channels)
                .map(|frame| {
                    frame.iter().copied().map(f32::from_sample_).sum::<f32>() / self.channels as f32
                })
                .collect();
            let block = self.resampler.push(&mono)?;
            // WASAPI may deliver no packets while the output is idle. Preserve
            // those gaps for the mic mix, allowing for normal callback jitter.
            let end = (elapsed.as_secs_f64() * RATE as f64) as usize;
            let start = end.saturating_sub(block.len());
            if start > self.pcm.len() + RATE as usize / 20 {
                self.pcm.resize(start, 0);
            }
            self.pcm.extend(block.into_iter().map(pcm16));
            Ok(())
        }

        pub(super) fn finish(&mut self) -> Vec<i16> {
            self.pcm.extend(self.resampler.drain().map(pcm16));
            std::mem::take(&mut self.pcm)
        }
    }
}

#[cfg(windows)]
mod backend {
    use super::*;
    use cpal::{
        FromSample, SampleFormat, SizedSample, Stream,
        traits::{DeviceTrait, HostTrait, StreamTrait},
    };
    use std::sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    };

    fn open<T: SizedSample>(
        device: &cpal::Device,
        config: &cpal::StreamConfig,
        track: Arc<Mutex<mix::Track>>,
        failed: Arc<AtomicBool>,
    ) -> Result<Stream>
    where
        f32: FromSample<T>,
    {
        let error = failed.clone();
        let started = Instant::now();
        // CPAL 0.17 enables AUDCLNT_STREAMFLAGS_LOOPBACK for input streams
        // built on an eRender endpoint.
        Ok(device.build_input_stream(
            config,
            move |data: &[T], _| {
                if !track
                    .lock()
                    .is_ok_and(|mut t| t.push(data, started.elapsed()).is_ok())
                {
                    failed.store(true, Ordering::Release);
                }
            },
            move |_| error.store(true, Ordering::Release),
            None,
        )?)
    }

    pub(super) fn run(ready: &Ready, stop: &Receiver<()>) -> Result<Vec<i16>> {
        let device = cpal::default_host()
            .default_output_device()
            .context("找不到系统默认输出设备")?;
        let name = device
            .description()
            .map(|d| d.name().to_owned())
            .unwrap_or_else(|_| "WASAPI 默认输出".into());
        let output = device
            .default_output_config()
            .context("无法获取系统输出格式")?;
        let config = output.config();
        let track = Arc::new(Mutex::new(mix::Track::new(
            config.sample_rate,
            config.channels,
        )?));
        let failed = Arc::new(AtomicBool::new(false));
        let stream = match output.sample_format() {
            SampleFormat::F32 => open::<f32>(&device, &config, track.clone(), failed.clone()),
            SampleFormat::I16 => open::<i16>(&device, &config, track.clone(), failed.clone()),
            SampleFormat::I32 => open::<i32>(&device, &config, track.clone(), failed.clone()),
            SampleFormat::I24 => open::<cpal::I24>(&device, &config, track.clone(), failed.clone()),
            format => bail!("不支持的系统输出格式 {format}"),
        }
        .context("WASAPI 系统声音内录不可用")?;
        stream.play().context("无法启动 WASAPI 内录")?;
        ready.send(Ok(name)).ok();
        while !failed.load(Ordering::Acquire)
            && matches!(
                stop.recv_timeout(Duration::from_millis(50)),
                Err(mpsc::RecvTimeoutError::Timeout)
            )
        {}
        drop(stream);
        Ok(track
            .lock()
            .map_err(|_| anyhow::anyhow!("系统声音采集异常"))?
            .finish())
    }
}

#[cfg(not(any(windows, target_os = "linux")))]
mod backend {
    use super::*;
    pub(super) fn run(_: &Ready, _: &Receiver<()>) -> Result<Vec<i16>> {
        bail!("此平台不支持系统声音内录")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stereo_to_pcm16_keeps_fractional_phase_between_packets() {
        for rate in [44100, 48000] {
            let mut track = mix::Track::new(rate, 2).unwrap();
            for chunk in [0.75_f32, -0.25].repeat(rate as usize).chunks(514) {
                track.push(chunk, Duration::ZERO).unwrap();
            }
            assert_eq!(track.finish(), vec![8192; 16000]);
        }
    }

    #[test]
    fn idle_render_endpoint_keeps_audio_on_meeting_timeline() {
        let mut track = mix::Track::new(16000, 2).unwrap();
        track
            .push(&[i16::MAX; 320], Duration::from_millis(1010))
            .unwrap();
        let pcm = track.finish();
        assert_eq!(&pcm[..16000], &[0; 16000]);
        assert_eq!(&pcm[16000..], &[i16::MAX; 160]);
    }

    #[cfg(target_os = "linux")]
    fn simulate(script: &'static str) -> Result<LoopbackHandle> {
        LoopbackCapture::launch(move |ready, stop| {
            let mut command = std::process::Command::new("sh");
            command.args(["-c", script]);
            backend::record(&mut command, "test", ready, stop)
        })
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn unusable_monitor_fails_before_reporting_ready() {
        assert!(simulate("exit 1").is_err());
        assert!(simulate("exec sleep 10").is_err());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn stop_reaps_unresponsive_child_and_keeps_complete_samples() {
        let handle =
            simulate(r#"trap '' TERM; printf '\064\022\377\377\001'; exec sleep 10"#).unwrap();
        assert!(handle.is_active());
        assert_eq!(handle.stop(), [0x1234, -1]);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn dropping_handle_reaps_the_recorder() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let pid_file = dir.path().join("pid");
        let mut command = std::process::Command::new("sh");
        command
            .args([
                "-c",
                r#"echo $$ > "$1"; printf '00'; exec sleep 10"#,
                "test",
            ])
            .arg(&pid_file);
        let handle = LoopbackCapture::launch(move |ready, stop| {
            backend::record(&mut command, "test", ready, stop)
        })?;
        let pid = std::fs::read_to_string(pid_file)?;
        let process = std::path::Path::new("/proc").join(pid.trim());
        assert!(process.exists());
        drop(handle);
        let start = Instant::now();
        while process.exists() && start.elapsed() < Duration::from_secs(1) {
            thread::sleep(Duration::from_millis(5));
        }
        assert!(!process.exists());
        Ok(())
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn unexpected_exit_returns_partial_track() {
        let handle = simulate(r"printf '\001\000'").unwrap();
        let start = Instant::now();
        while handle.is_active() && start.elapsed() < Duration::from_secs(1) {
            thread::sleep(Duration::from_millis(5));
        }
        assert!(!handle.is_active());
        assert_eq!(handle.stop(), [1]);
    }

    #[cfg(target_os = "linux")]
    #[test]
    #[ignore = "plays one second of audio on the default PipeWire sink"]
    fn live_loopback() -> Result<()> {
        use std::{
            io::Write,
            process::{Command, Stdio},
        };
        let handle = LoopbackCapture::start()?;
        let mut player = Command::new("pw-play")
            .args(["--raw", "--rate=48000", "--channels=1", "--format=s16", "-"])
            .stdin(Stdio::piped())
            .spawn()?;
        let tone: Vec<u8> = (0..48000)
            .flat_map(|i| {
                let phase = std::f64::consts::TAU * 440. * i as f64 / 48000.;
                ((phase.sin() * 2000.) as i16).to_le_bytes()
            })
            .collect();
        player.stdin.take().unwrap().write_all(&tone)?;
        assert!(player.wait()?.success());
        thread::sleep(Duration::from_millis(200));
        let source = handle.source_name().to_owned();
        let pcm = handle.stop();
        let peak = pcm
            .iter()
            .map(|s| s.unsigned_abs())
            .max()
            .unwrap_or_default();
        let nonzero = pcm.iter().filter(|&&s| s != 0).count();
        let crossings = pcm.windows(2).filter(|w| w[0] <= 0 && w[1] > 0).count();
        eprintln!(
            "{source}: samples={}, nonzero={nonzero}, peak={peak}, positive crossings={crossings}",
            pcm.len()
        );
        assert!((15000..=24000).contains(&pcm.len()));
        assert!(peak > 10 && nonzero > 14000 && (420..=465).contains(&crossings));
        Ok(())
    }
}
