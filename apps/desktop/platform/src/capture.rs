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
#[derive(Default)]
struct Health {
    frames: AtomicUsize,
    error: AtomicU8,
}
impl Health {
    fn backlog(&self, rate: u32) -> usize {
        (self.frames.load(Ordering::Acquire) * 16000).div_ceil(rate as usize)
    }
}
struct Block {
    convert: Box<dyn FnOnce() -> Vec<f32> + Send>,
    frames: usize,
    at: Instant,
    capture: cpal::StreamInstant,
}
pub struct Chunk {
    pub samples: Vec<f32>,
    pub at: Instant,
    pub backlog: usize,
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
            let delay = timestamp
                .callback
                .duration_since(&timestamp.capture)
                .unwrap_or_default();
            let at = Instant::now()
                .checked_sub(delay)
                .unwrap_or_else(Instant::now);
            lost.frames.fetch_add(frames, Ordering::Release);
            let raw = data.to_vec();
            if tx
                .try_send(Block {
                    frames,
                    at,
                    capture: timestamp.capture,
                    convert: Box::new(move || raw.into_iter().map(f32::from_sample_).collect()),
                })
                .is_err()
            {
                lost.error.store(2, Ordering::Release)
            }
        },
        move |err| {
            failed.error.fetch_max(
                if matches!(
                    err,
                    cpal::StreamError::DeviceNotAvailable | cpal::StreamError::StreamInvalidated
                ) {
                    1
                } else {
                    2
                },
                Ordering::Release,
            );
        },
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
    previous: Option<(cpal::StreamInstant, usize)>,
    pub fallback: bool,
}
impl Mic {
    pub fn start_if(uid: Option<&str>, active: impl Fn() -> bool) -> Result<Option<Self>> {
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
        let lost = Arc::new(Health::default());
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
            fallback,
        }))
    }
    pub fn invalidated(&self) -> bool {
        self.lost.error.load(Ordering::Acquire) == 1
    }
    pub fn default_changed(&self) -> bool {
        self.follow_default
            && cpal::default_host()
                .default_input_device()
                .and_then(|d| d.id().ok())
                .is_some_and(|id| id != self.device)
    }
    pub fn check(&self) -> Result<()> {
        ensure!(
            self.lost.error.load(Ordering::Acquire) < 2,
            "录音不完整，权限、设备错误或队列溢出"
        );
        Ok(())
    }
    // A new physical stream always gets its own receiver and resampler.
    // Dropping the old receiver fences callbacks even if the device fires late.
    pub fn read(&mut self) -> Result<Option<Chunk>> {
        self.check()?;
        let Ok(block) = self.rx.try_recv() else {
            return Ok(None);
        };
        let backlog = self.lost.backlog(self.rate);
        self.lost.frames.fetch_sub(block.frames, Ordering::AcqRel);
        if let Some((prev, n)) = self.previous {
            let elapsed = block
                .capture
                .duration_since(&prev)
                .context("录音不完整，时间戳倒退")?;
            let expected = Duration::from_secs_f64(n as f64 / self.rate as f64);
            ensure!(
                elapsed.abs_diff(expected) < Duration::from_millis(100),
                "录音不完整，音频时间戳断裂"
            );
        }
        self.previous = Some((block.capture, block.frames));
        let samples = self.resampler.push(&(block.convert)())?;
        Ok(Some(Chunk {
            at: block.at,
            samples,
            backlog,
        }))
    }
    pub fn stop(mut self) -> Result<Chunk> {
        drop(self.stream.take());
        self.check()?;
        let backlog = self.lost.backlog(self.rate);
        let mut samples = vec![];
        let mut at = Instant::now();
        while let Some(block) = self.read()? {
            at = at.min(block.at);
            samples.extend(block.samples)
        }
        samples.extend(self.resampler.drain());
        Ok(Chunk {
            samples,
            backlog,
            at,
        })
    }
}
#[test]
fn variable_blocks_and_retired_stream() {
    let state = Health::default();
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
