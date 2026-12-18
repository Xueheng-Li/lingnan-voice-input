use anyhow::{Context, Result, bail, ensure};
use cpal::{
    FromSample, SampleFormat as F, SizedSample, Stream, StreamConfig,
    traits::{DeviceTrait, HostTrait, StreamTrait},
};
use lingnan_core::audio::Resampler;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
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
type Block = Box<dyn FnOnce() -> Vec<f32> + Send>;
fn open<T: SizedSample + Send + Copy + 'static>(
    device: &cpal::Device,
    config: &StreamConfig,
    tx: Sender<Block>,
    lost: Arc<AtomicBool>,
) -> Result<Stream>
where
    f32: FromSample<T>,
{
    let failed = lost.clone();
    Ok(device.build_input_stream(
        config,
        move |data: &[T], _| {
            let raw = data.to_vec();
            if tx
                .try_send(Box::new(move || {
                    raw.into_iter().map(f32::from_sample_).collect()
                }))
                .is_err()
            {
                lost.store(true, Ordering::Release)
            }
        },
        move |_| failed.store(true, Ordering::Release),
        None,
    )?)
}
pub struct Mic {
    stream: Option<Stream>,
    rx: Receiver<Block>,
    lost: Arc<AtomicBool>,
    resampler: Resampler,
    pub name: String,
    pub fallback: bool,
}
impl Mic {
    pub fn start(uid: Option<&str>) -> Result<Self> {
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
        let device = if let Some(d) = saved {
            d
        } else if default.as_ref().is_some_and(external) {
            default.unwrap()
        } else if let Some(d) = host.input_devices()?.find(external) {
            d
        } else {
            fallback = uid.is_some();
            default.context("找不到输入设备")?
        };
        let name = device.description()?.name().to_owned();
        let input = device.default_input_config()?;
        let config = input.config();
        let resampler = Resampler::new(config.sample_rate, config.channels as usize)?;
        let (tx, rx) = mpsc::channel(256);
        let lost = Arc::new(AtomicBool::new(false));
        macro_rules! formats {
            ($($f:ident: $t:ty),*) => {
                match input.sample_format() {
                    $(F::$f => open::<$t>(&device, &config, tx, lost.clone()),)*
                    _ => bail!("不支持的输入格式")
                }
            }
        }
        let stream = formats!(
            I8: i8, I16: i16, I24: cpal::I24, I32: i32, I64: i64,
            U8: u8, U16: u16, U24: cpal::U24, U32: u32, U64: u64,
            F32: f32, F64: f64
        )
        .context("无法启动麦克风，请检查麦克风隐私设置")?;
        stream.play()?;
        Ok(Self {
            stream: Some(stream),
            rx,
            lost,
            resampler,
            name,
            fallback,
        })
    }
    pub fn check(&self) -> Result<()> {
        ensure!(
            !self.lost.load(Ordering::Acquire),
            "录音不完整，输入设备中断或队列溢出"
        );
        Ok(())
    }
    pub async fn next(&mut self) -> Result<(Vec<f32>, usize)> {
        self.check()?;
        let block = self.rx.recv().await.context("录音中断")?;
        let samples = self.resampler.push(&block())?;
        let backlog = self.rx.len() * samples.len();
        Ok((samples, backlog))
    }
    pub fn stop(mut self) -> Result<Vec<f32>> {
        drop(self.stream.take());
        self.check()?;
        let mut samples = vec![];
        while let Ok(raw) = self.rx.try_recv() {
            samples.extend(self.resampler.push(&raw())?)
        }
        samples.extend(self.resampler.drain());
        Ok(samples)
    }
}
