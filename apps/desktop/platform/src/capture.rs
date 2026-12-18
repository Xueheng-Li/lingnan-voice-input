use crate::desktop::Fence;
use anyhow::{Context, Result, bail, ensure};
use cpal::{
    FromSample, SampleFormat as F, SizedSample, Stream, StreamConfig,
    traits::{DeviceTrait, HostTrait, StreamTrait},
};
use lingnan_core::audio::Resampler;
use std::sync::{
    Arc,
    atomic::{AtomicU8, AtomicUsize, Ordering},
};
use tokio::sync::mpsc::{self, Receiver, Sender};

pub fn inputs() -> Result<Vec<(String, String)>> {
    Ok(cpal::default_host()
        .input_devices()?
        .filter_map(|d| {
            Some((
                d.id().ok()?.to_string(),
                d.description().ok()?.name().to_owned(),
            ))
        })
        .collect())
}
use std::time::{Duration, Instant};
struct Health {
    fence: Fence,
    id: u64,
    frames: AtomicUsize,
    error: AtomicU8,
}
impl Health {
    fn fail(&self) {
        self.error.store(1, Ordering::Release);
        self.fence.interrupt(
            self.id,
            "录音不完整，设备失效、时钟异常或队列溢出，请重新开始",
        );
    }
    fn backlog(&self, rate: u32) -> usize {
        (self.frames.load(Ordering::Acquire) * 16000).div_ceil(rate as usize)
    }
}
struct Block {
    convert: Box<dyn FnOnce() -> Vec<f32> + Send>,
    frames: usize,
    at: Instant,
    received: Instant,
    capture: cpal::StreamInstant,
}

const MAX_GAP: Duration = Duration::from_millis(100);

#[derive(Clone, Copy)]
struct PacketClock {
    capture: cpal::StreamInstant,
    received: Instant,
    period: Duration,
    correction: Duration,
}

impl PacketClock {
    // WASAPI can drain several queued packets in a burst. In a Win11 trace,
    // device positions advanced 625807, 626255, 626703, 627151, yet the
    // third packet's QPC went back 8.97 ms. Preserve FIFO sample order and
    // hold the clock at its high-water mark for ONE such packet only.
    fn observe(
        mut self,
        previous: Option<Self>,
        wasapi: bool,
        cutoff: Option<Instant>,
    ) -> Result<Self> {
        let Some(prev) = previous else {
            return Ok(self);
        };
        if let Some(delta) = self.capture.duration_since(&prev.capture) {
            ensure!(
                delta.saturating_add(prev.correction).abs_diff(prev.period) < MAX_GAP,
                "音频时间戳断裂，间隔 {delta:?}，预期 {:?}",
                prev.period
            );
            return Ok(self);
        }
        let back = prev
            .capture
            .duration_since(&self.capture)
            .context("音频时间戳无效")?;
        // Never infer a partial prefix from a regressed timestamp: the
        // entire packet must have arrived before the immutable stop fence.
        ensure!(
            wasapi
                && prev.correction.is_zero()
                && back <= prev.period.min(Duration::from_millis(20))
                && self
                    .received
                    .checked_duration_since(prev.received)
                    .is_some_and(|d| d <= (prev.period / 2).min(Duration::from_millis(5)))
                && cutoff.is_none_or(|end| self.received <= end),
            "音频时间戳倒退 {back:?}"
        );
        self.capture = prev.capture;
        self.correction = back;
        Ok(self)
    }
}

pub(crate) fn continuous(a: Instant, b: Instant) -> bool {
    a.max(b).duration_since(a.min(b)) < MAX_GAP
}
/// Never let a rejected input frame contribute to the resampler's tail.
fn prefix(at: Instant, frames: usize, rate: u32, cutoff: Option<Instant>) -> usize {
    cutoff.map_or(frames, |until| {
        let ns = until.saturating_duration_since(at).as_nanos();
        (ns * u128::from(rate) / 1_000_000_000).min(frames as u128) as usize
    })
}
pub struct Chunk {
    pub end: Option<Instant>,
    pub samples: Vec<f32>,
    pub at: Instant,
    pub backlog: usize,
}

// With ALSA's elapsed-time clock the first capture can precede stream
// creation. CPAL 0.17.3 stores a negative subsecond remainder as u32.
// Only repair this noncanonical representation within the startup window.
#[cfg(target_os = "linux")]
fn alsa_capture(ts: cpal::InputStreamTimestamp) -> cpal::StreamInstant {
    use cpal::StreamInstant;
    if (StreamInstant::new(0, 0)..StreamInstant::new(0, 100_000_000)).contains(&ts.callback)
        && let Some(before_zero) = StreamInstant::new(0, u32::MAX).duration_since(&ts.capture)
        && before_zero < Duration::from_millis(100)
    {
        // u32::MAX represents -1 ns.
        return StreamInstant::new(-1, 999_999_999 - before_zero.subsec_nanos());
    }
    ts.capture
}

// WASAPI GetBuffer timestamps are QPC-based. CPAL 0.17 samples the
// audio clock for callback time, which may still be zero or one device
// period behind. Read QPC directly without changing any capture times.
#[cfg(windows)]
fn wasapi_delay(capture: cpal::StreamInstant) -> Option<Duration> {
    use windows_sys::Win32::System::Performance::{
        QueryPerformanceCounter, QueryPerformanceFrequency,
    };
    let (mut frequency, mut ticks) = (0, 0);
    // SAFETY: both output pointers refer to live writable i64 values.
    if unsafe { QueryPerformanceFrequency(&mut frequency) } == 0
        || frequency <= 0
        || unsafe { QueryPerformanceCounter(&mut ticks) } == 0
        || ticks < 0
    {
        return None;
    }
    let nanos = (i128::from(ticks % frequency) * 1_000_000_000 / i128::from(frequency)) as u32;
    cpal::StreamInstant::new(ticks / frequency, nanos).duration_since(&capture)
}

fn open<T: SizedSample + Send + Copy + 'static>(
    device: &cpal::Device,
    config: &StreamConfig,
    tx: Sender<Block>,
    lost: Arc<Health>,
) -> Result<Stream>
where
    f32: FromSample<T>,
{
    let failed = lost.clone();
    let channels = config.channels as usize;
    Ok(device.build_input_stream(
        config,
        move |data: &[T], info| {
            let frames = data.len() / channels;
            let timestamp = info.timestamp();
            #[cfg(target_os = "linux")]
            let capture = alsa_capture(timestamp);
            #[cfg(not(target_os = "linux"))]
            let capture = timestamp.capture;
            #[cfg(windows)]
            let delay = wasapi_delay(capture);
            #[cfg(not(windows))]
            let delay = timestamp.callback.duration_since(&capture);
            let received = Instant::now();
            let Some(at) = delay.and_then(|delay| received.checked_sub(delay)) else {
                lost.fail();
                return;
            };
            lost.frames.fetch_add(frames, Ordering::Release);
            let raw = data.to_vec();
            if tx
                .try_send(Block {
                    frames,
                    at,
                    received,
                    capture,
                    convert: Box::new(move || raw.into_iter().map(f32::from_sample_).collect()),
                })
                .is_err()
            {
                lost.fail()
            }
        },
        move |_| failed.fail(),
        None,
    )?)
}
pub struct Mic {
    stream: Option<Stream>,
    rx: Receiver<Block>,
    lost: Arc<Health>,
    resampler: Resampler,
    pub name: String,
    rate: u32,
    device: cpal::DeviceId,
    follow_default: bool,
    previous: Option<PacketClock>,
    pub fallback: bool,
    opened: Instant,
    last_end: Option<Instant>,
    prior_stream: Option<Instant>,
}
impl Mic {
    pub fn start_if(
        uid: Option<&str>,
        fence: Fence,
        id: u64,
        prior_stream: Option<Instant>,
        active: impl Fn() -> bool,
    ) -> Result<Option<Self>> {
        let host = cpal::default_host();
        let saved = uid
            .and_then(|s| s.parse().ok())
            .and_then(|id| host.device_by_id(&id));
        let default = host.default_input_device();
        let external = |d: &cpal::Device| {
            d.description().is_ok_and(|s| {
                s.name()
                    .split_whitespace()
                    .collect::<Vec<_>>()
                    .join(" ")
                    .eq_ignore_ascii_case("External USB Mic")
            })
        };
        let mut fallback = false;
        let mut follow_default = false;
        let device = if let Some(d) = saved {
            d
        } else if default.as_ref().is_some_and(external) {
            default.unwrap()
        } else if let Some(d) = host.input_devices()?.find(external) {
            d
        } else {
            fallback = uid.is_some();
            follow_default = true;
            default.context("找不到输入设备")?
        };
        let name = device.description()?.name().to_owned();
        let input = device.default_input_config()?;
        let config = input.config();
        let resampler = Resampler::new(config.sample_rate, config.channels as usize)?;
        let (tx, rx) = mpsc::channel(256);
        let lost = Arc::new(Health {
            fence,
            id,
            frames: AtomicUsize::default(),
            error: AtomicU8::default(),
        });
        macro_rules! formats {
            ($($f:ident: $t:ty),*) => {
                match input.sample_format() {
                    $(F::$f => open::<$t>(&device, &config, tx, lost.clone()),)*
                    _ => bail!("不支持的输入格式")
                }
            }
        }
        if !active() {
            return Ok(None);
        }
        let stream = formats!(
            I8: i8, I16: i16, I24: cpal::I24, I32: i32, I64: i64,
            U8: u8, U16: u16, U24: cpal::U24, U32: u32, U64: u64,
            F32: f32, F64: f64
        )
        .context("无法启动麦克风，请检查麦克风隐私设置")?;
        if !active() {
            return Ok(None);
        }
        stream.play()?;
        Ok(Some(Self {
            stream: Some(stream),
            rx,
            lost,
            resampler,
            name,
            rate: config.sample_rate,
            device: device.id()?,
            follow_default,
            previous: None,
            opened: Instant::now(),
            last_end: None,
            prior_stream,
            fallback,
        }))
    }
    pub fn default_changed(&self) -> bool {
        self.follow_default
            && cpal::default_host()
                .default_input_device()
                .and_then(|d| d.id().ok())
                .is_some_and(|id| id != self.device)
    }
    pub fn check(&self) -> Result<()> {
        let until = self
            .lost
            .fence
            .stop(self.lost.id)
            .map_or_else(Instant::now, |(_, at)| at);
        if self.rx.is_empty()
            && until.saturating_duration_since(self.last_end.unwrap_or(self.opened))
                >= Duration::from_millis(1800)
        {
            self.lost
                .fence
                .interrupt(self.lost.id, "录音不完整，采集断流，请重新开始");
            bail!("录音不完整，采集断流，请重新开始")
        }
        ensure!(
            self.lost.error.load(Ordering::Acquire) == 0,
            "录音不完整，权限、设备错误或队列溢出"
        );
        Ok(())
    }
    // A new physical stream always gets its own receiver and resampler.
    // Dropping the old receiver fences callbacks even if the device fires late.
    pub fn read(&mut self) -> Result<Option<Chunk>> {
        let result = self.read_block();
        if result.is_err() {
            self.lost.fail()
        }
        result
    }
    fn read_block(&mut self) -> Result<Option<Chunk>> {
        self.check()?;
        let Ok(block) = self.rx.try_recv() else {
            return Ok(None);
        };
        let backlog = self.lost.backlog(self.rate);
        self.lost.frames.fetch_sub(block.frames, Ordering::AcqRel);
        let cutoff = self.lost.fence.stop(self.lost.id).map(|(_, at)| at);
        let keep = prefix(block.at, block.frames, self.rate, cutoff);
        if keep == 0 {
            return Ok(None);
        }
        if let Some(end) = self.prior_stream.take() {
            ensure!(
                continuous(end, block.at),
                "录音不完整，切换设备时音频断裂，请重新开始"
            );
        }
        let clock = PacketClock {
            capture: block.capture,
            received: block.received,
            period: Duration::from_secs_f64(block.frames as f64 / self.rate as f64),
            correction: Duration::ZERO,
        }
        .observe(self.previous, cfg!(windows), cutoff)
        .inspect_err(|_| {
            self.lost
                .fence
                .interrupt(self.lost.id, "录音中断，音频时钟不连续，请重试");
        })?;
        self.previous = Some(clock);
        // Keep the original (older) capture time for focus age checks.
        // A backstep cannot move the watchdog or device handoff backwards.
        let end = block.at + Duration::from_secs_f64(keep as f64 / self.rate as f64);
        self.last_end = Some(if clock.correction.is_zero() {
            end
        } else {
            self.last_end.map_or(end, |last| last.max(end))
        });
        let raw = (block.convert)();
        let samples = self
            .resampler
            .push(&raw[..keep * (raw.len() / block.frames)])?;
        Ok(Some(Chunk {
            at: block.at,
            end: self.last_end,
            samples,
            backlog,
        }))
    }
    pub fn stop(mut self) -> Result<Chunk> {
        self.check()?;
        drop(self.stream.take());
        self.check()?;
        let backlog = self.lost.backlog(self.rate);
        let mut samples = vec![];
        let mut at = Instant::now();
        while let Some(block) = self.read()? {
            at = at.min(block.at);
            samples.extend(block.samples)
        }
        self.check()?;
        if let Some(end) = self.last_end.or(self.prior_stream) {
            let cutoff = self
                .lost
                .fence
                .stop(self.lost.id)
                .map_or_else(Instant::now, |(_, at)| at);
            ensure!(
                cutoff.saturating_duration_since(end) < Duration::from_millis(1800),
                "录音不完整，末块超时，请重新开始"
            );
        }
        samples.extend(self.resampler.drain());
        Ok(Chunk {
            end: self.last_end.or(self.prior_stream),
            samples,
            backlog,
            at,
        })
    }
}
#[test]
fn variable_blocks_and_retired_stream() {
    let state = Health {
        fence: Fence::default(),
        id: 0,
        frames: AtomicUsize::default(),
        error: AtomicU8::default(),
    };
    for n in std::iter::once(160).chain(std::iter::repeat_n(512, 100)) {
        state.frames.fetch_add(n, Ordering::Release);
    }
    state.frames.fetch_sub(160, Ordering::AcqRel);
    assert_eq!(state.backlog(16000), 51200);
    assert_eq!(state.backlog(48000), 17067);
    let (old, rx) = mpsc::channel::<u8>(1);
    drop(rx);
    let (_new, mut next) = mpsc::channel::<u8>(1);
    assert!(old.try_send(1).is_err());
    assert!(next.try_recv().is_err())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop::{Event, channel};
    use lingnan_core::{audio::wav, insertion::Reason};

    // Win11 26H2 shared capture at 48 kHz. The endpoint advances by 448
    // device frames at 44.1 kHz even across the one reordered QPC sample.
    fn win11_burst() -> [PacketClock; 4] {
        let base = Instant::now();
        [
            (811_379_100, 833_875_990, 487),
            (822_050_000, 834_202_550, 488),
            (813_080_100, 834_895_730, 487),
            (823_924_700, 845_922_990, 488),
        ]
        .map(|(capture, received, frames)| PacketClock {
            capture: cpal::StreamInstant::new(10378, capture),
            received: base + Duration::from_nanos(received),
            period: Duration::from_secs_f64(f64::from(frames) / 48_000.0),
            correction: Duration::ZERO,
        })
    }

    #[test]
    fn wasapi_burst_holds_one_regression_then_resumes_the_device_clock() {
        let [a, b, c, d] = win11_burst();
        let b = b.observe(Some(a), true, None).unwrap();
        let repaired = c.observe(Some(b), true, Some(c.received)).unwrap();
        assert_eq!(repaired.capture, b.capture);
        assert_eq!(repaired.correction, Duration::from_nanos(8_969_900));
        let next = d.observe(Some(repaired), true, None).unwrap();
        assert_eq!(next.capture, d.capture);
        assert!(next.correction.is_zero());
    }

    #[test]
    fn wasapi_repair_cannot_mask_cutoff_reset_repeated_regression_or_real_gap() {
        let [_, b, c, _] = win11_burst();
        assert!(c.observe(Some(b), false, None).is_err());
        assert!(
            c.observe(Some(b), true, Some(c.received - Duration::from_nanos(1)))
                .is_err()
        );
        let late = PacketClock {
            received: b.received + Duration::from_millis(6),
            ..c
        };
        assert!(late.observe(Some(b), true, None).is_err());
        let reset = PacketClock {
            capture: cpal::StreamInstant::new(0, 0),
            ..c
        };
        assert!(reset.observe(Some(b), true, None).is_err());
        let repaired = c.observe(Some(b), true, None).unwrap();
        assert!(c.observe(Some(repaired), true, None).is_err());
        for prev in [b, repaired] {
            // Use the raw pre-correction stamp so even a gap on the first
            // packet after a repair is checked against the full 100 ms.
            let raw = prev.capture.sub(prev.correction).unwrap();
            let gap = PacketClock {
                capture: raw.add(prev.period + MAX_GAP).unwrap(),
                ..c
            };
            assert!(gap.observe(Some(prev), true, None).is_err());
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn alsa_startup_wrap_preserves_latency_and_continuity() {
        use cpal::{InputStreamTimestamp, StreamInstant};
        let mut ts = InputStreamTimestamp {
            callback: StreamInstant::new(0, 10_656_251),
            capture: StreamInstant::new(0, 4_294_557_788),
        };
        let first = alsa_capture(ts);
        assert_eq!(
            ts.callback.duration_since(&first),
            Some(Duration::from_nanos(11_065_759))
        );
        ts.capture = StreamInstant::new(0, 11_200_469);
        ts.callback = StreamInstant::new(0, 22_266_228);
        assert_eq!(
            alsa_capture(ts).duration_since(&first),
            Some(Duration::from_nanos(11_609_977))
        );
        // Genuine future timestamps and out-of-window corruption still fail.
        for (callback, capture) in [
            (10, 11),
            (100_000_000, u32::MAX),
            (0, u32::MAX - 100_000_000),
        ] {
            ts.callback = StreamInstant::new(0, callback);
            ts.capture = StreamInstant::new(0, capture);
            assert!(ts.callback.duration_since(&alsa_capture(ts)).is_none());
        }
    }
    fn fake(fence: Fence, rate: u32) -> (Sender<Block>, Mic) {
        let (tx, rx) = mpsc::channel(8);
        (
            tx,
            Mic {
                rx,
                stream: None,
                lost: Arc::new(Health {
                    fence,
                    id: 1,
                    frames: AtomicUsize::new(0),
                    error: AtomicU8::new(0),
                }),
                resampler: Resampler::new(rate, 2).unwrap(),
                name: "mock".into(),
                rate,
                device: cpal::DeviceId(cpal::available_hosts()[0], "mock".into()),
                follow_default: false,
                previous: None,
                fallback: false,
                opened: Instant::now(),
                last_end: None,
                prior_stream: None,
            },
        )
    }

    #[test]
    fn win11_burst_reaches_resampler_once_in_fifo_order_only_on_wasapi() {
        let (events, _rx, fence) = channel();
        events.emit(Event::Toggle);
        let (tx, mut mic) = fake(fence.clone(), 48000);
        let start = Instant::now() - Duration::from_millis(80);
        let burst = win11_burst();
        let mut reference = Resampler::new(48000, 2).unwrap();
        let mut expected = Vec::new();
        for (i, packet) in burst.iter().enumerate() {
            let frames = [487, 488, 487, 488][i];
            let raw = vec![(i + 1) as f32 / 8.; frames * 2];
            expected.extend(reference.push(&raw).unwrap());
            mic.lost.frames.fetch_add(frames, Ordering::Release);
            tx.try_send(Block {
                frames,
                capture: packet.capture,
                at: start + packet.capture.duration_since(&burst[0].capture).unwrap(),
                received: start
                    + Duration::from_millis(22)
                    + packet.received.duration_since(burst[0].received),
                convert: Box::new(move || raw),
            })
            .ok()
            .unwrap();
        }
        expected.extend(reference.drain());
        let mut samples = vec![];
        for i in 0..4 {
            if i == 2 && !cfg!(windows) {
                assert!(mic.read().is_err());
                assert!(fence.fault(1).unwrap().contains("音频时钟"));
                assert!(!fence.commit(1));
                return;
            }
            samples.extend(mic.read().unwrap().unwrap().samples);
        }
        samples.extend(mic.stop().unwrap().samples);
        assert_eq!(samples, expected);
        assert!(fence.commit(1));
    }

    async fn assert_upload(samples: &[f32]) {
        use lingnan_core::{
            asr::{Asr, Source},
            config::Mode,
        };
        use std::{
            io::{Read, Write},
            net::TcpListener,
        };
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let api = Asr::new(&format!("http://{}", listener.local_addr().unwrap()), None).unwrap();
        let peer = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut request = vec![];
            let mut buf = [0; 4096];
            while !(request.ends_with(b"--\r\n") && request.windows(4).any(|s| s == b"RIFF")) {
                let n = stream.read(&mut buf).unwrap();
                assert!(n > 0 && request.len() < 32768);
                request.extend_from_slice(&buf[..n]);
            }
            let start = request.windows(4).position(|s| s == b"RIFF").unwrap();
            let expected = wav(&[0.25; 960]).unwrap();
            assert_eq!(&request[start..start + expected.len()], expected.as_slice());
            assert!(request[start + expected.len()..].starts_with(b"\r\n--"));
            stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 13\r\n\r\n{\"text\":\"ok\"}")
                .unwrap();
        });
        assert_eq!(
            api.transcribe(&wav(samples).unwrap(), None, Mode::Standard, Source::Manual)
                .await
                .unwrap(),
            "ok"
        );
        peer.join().unwrap();
    }
    #[tokio::test]
    async fn cutoff_visible_during_lookup_and_raw_crossing_frames_never_reach_wav() {
        for rate in [16000, 44100, 48000] {
            let (events, _rx, f) = channel();
            events.emit(Event::Toggle);
            let (tx, mic) = fake(f.clone(), rate);
            let health = mic.lost.clone();
            let (release, resume) = std::sync::mpsc::channel();
            let delayed = f.clone();
            let query = std::thread::spawn(move || {
                delayed.capture_stop(1, || {
                    resume.recv_timeout(Duration::from_secs(2)).unwrap();
                    Err(Reason::Secure)
                })
            });
            let until = Instant::now() + Duration::from_secs(1);
            let cutoff = loop {
                if let Some((_, at)) = f.stop(1) {
                    break at;
                }
                assert!(Instant::now() < until);
                std::thread::yield_now()
            };
            // 40 ms queued, a block straddling stop by 20 ms, then entirely new audio.
            let frames = rate as usize / 25;
            for i in 0..3 {
                let at = cutoff - Duration::from_millis(60) + Duration::from_millis(40 * i);
                let mut raw = vec![0.25; 2 * frames];
                if i == 1 {
                    raw[frames..].fill(0.75)
                }
                if i == 2 {
                    raw.fill(0.75)
                }
                health.frames.fetch_add(frames, Ordering::Release);
                tx.try_send(Block {
                    frames,
                    at,
                    received: at + Duration::from_millis(40),
                    capture: cpal::StreamInstant::new(1, (40_000_000 * i) as u32),
                    convert: Box::new(move || raw),
                })
                .ok()
                .unwrap();
            }
            let chunk = mic.stop().unwrap();
            assert_eq!(chunk.backlog, 1920);
            assert_eq!(wav(&chunk.samples).unwrap(), wav(&[0.25; 960]).unwrap());
            release.send(()).unwrap();
            query.join().unwrap();
            assert_upload(&chunk.samples).await;
            assert_eq!(f.stop(1), Some((Err(Reason::Secure), cutoff)));
        }
    }
    #[test]
    fn real_stall_blocks_drain_and_inflight_work() {
        let (events, _rx, f) = channel();
        events.emit(Event::Toggle);
        let (tx, mut mic) = fake(f.clone(), 16000);
        mic.lost.frames.store(1024, Ordering::Release);
        tx.try_send(Block {
            at: Instant::now() - Duration::from_millis(64),
            received: Instant::now(),
            frames: 1024,
            capture: cpal::StreamInstant::new(1, 0),
            convert: Box::new(|| vec![0.1; 2048]),
        })
        .ok()
        .unwrap();
        let mut pipe = lingnan_core::vad::Pipeline::new(
            lingnan_core::config::Config::default().snapshot(false, false),
            None,
        );
        assert!(pipe.push(&mic.read().unwrap().unwrap().samples).is_empty());
        std::thread::sleep(Duration::from_millis(1810));
        assert!(mic.check().is_err());
        assert!(!f.valid(1) && f.fault(1).is_some());
        assert!(mic.stop().is_err());
        assert!(!f.commit(1));
    }
    #[test]
    fn invalidation_wins_over_stop_and_late_callback() {
        for during_stop in [true, false] {
            let (events, _rx, f) = channel();
            events.emit(Event::Toggle);
            let (_tx, mic) = fake(f.clone(), 16000);
            let old = mic.lost.clone();
            if during_stop {
                f.capture_stop(1, || {
                    old.fail();
                    Err(Reason::Unknown)
                })
            } else {
                old.fail();
                events.emit(Event::Toggle)
            }
            assert!(mic.stop().is_err());
            assert!(f.fault(1).is_some() && !f.valid(1) && !f.commit(1));
            events.emit(Event::Toggle);
            old.fail();
            assert!(f.valid(2));
        }
        let now = Instant::now();
        assert!(!continuous(now, now + Duration::from_millis(100)));
    }
}
