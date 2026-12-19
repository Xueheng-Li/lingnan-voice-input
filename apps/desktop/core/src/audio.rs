use anyhow::{Result, ensure};
use std::{io::Cursor, path::Path};
pub const RATE: u32 = 16000;

/// Integrate each input sample over the output clock. Integer phase prevents
/// drift or lost frames across 44.1 kHz callback boundaries.
pub struct Resampler {
    rate: u32,
    channels: usize,
    phase: u32,
    sum: f64,
}
impl Resampler {
    pub fn new(rate: u32, channels: usize) -> Result<Self> {
        ensure!(
            (8000..=384000).contains(&rate) && matches!(channels, 1 | 2),
            "不支持的采样率或声道布局"
        );
        Ok(Self {
            rate,
            channels,
            phase: 0,
            sum: 0.,
        })
    }
    pub fn push(&mut self, input: &[f32]) -> Result<Vec<f32>> {
        ensure!(input.len().is_multiple_of(self.channels), "不完整的音频帧");
        let mut output = Vec::new();
        for frame in input.chunks_exact(self.channels) {
            let sample = frame.iter().sum::<f32>() / self.channels as f32;
            ensure!(sample.is_finite(), "无效音频");
            let mut left = RATE;
            while left > 0 {
                let n = left.min(self.rate - self.phase);
                self.sum += sample.clamp(-1., 1.) as f64 * n as f64;
                self.phase += n;
                left -= n;
                if self.phase == self.rate {
                    output.push(self.drain().unwrap())
                }
            }
        }
        Ok(output)
    }
    pub fn drain(&mut self) -> Option<f32> {
        if self.phase == 0 {
            return None;
        }
        let value = (self.sum / self.phase as f64) as f32;
        self.sum = 0.;
        self.phase = 0;
        Some(value)
    }
}
pub fn read_wav(path: &Path) -> Result<impl Iterator<Item = Result<Vec<f32>>> + use<>> {
    let reader = hound::WavReader::open(path)?;
    let spec = reader.spec();
    ensure!(
        spec.sample_format == hound::SampleFormat::Int && spec.bits_per_sample == 16,
        "需要 PCM16 WAV"
    );
    let mut resampler = Resampler::new(spec.sample_rate, spec.channels as usize)?;
    ensure!(reader.len() != 0, "空 WAV");
    let mut samples = reader.into_samples::<i16>();
    let mut done = false;
    Ok(std::iter::from_fn(move || {
        if done {
            return None;
        }
        let mut block = Vec::with_capacity(8192);
        for sample in samples.by_ref().take(8192) {
            match sample {
                Ok(s) => block.push(s as f32 / 32767.),
                Err(e) => {
                    done = true;
                    return Some(Err(e.into()));
                }
            }
        }
        done = block.len() < 8192;
        Some(resampler.push(&block).map(|mut samples| {
            if done {
                samples.extend(resampler.drain())
            }
            samples
        }))
    }))
}
pub fn wav(samples: &[f32]) -> Result<Vec<u8>> {
    let mut bytes = Cursor::new(Vec::new());
    let mut writer = hound::WavWriter::new(
        &mut bytes,
        hound::WavSpec {
            channels: 1,
            sample_rate: RATE,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        },
    )?;
    for &v in samples {
        writer.write_sample((v.clamp(-1., 1.) * 32767.).round() as i16)?
    }
    writer.finalize()?;
    Ok(bytes.into_inner())
}
#[test]
fn stereo_clock_and_header() {
    for rate in [44100, 48000, 16000] {
        let mut r = Resampler::new(rate, 2).unwrap();
        let mut samples = Vec::new();
        for block in [0., 1.].repeat(rate as usize).chunks(134) {
            samples.extend(r.push(block).unwrap())
        }
        assert_eq!(samples, vec![0.5; 16000]);
        assert!(r.drain().is_none());
        let b = wav(&samples).unwrap();
        assert_eq!(&b[..4], b"RIFF");
        assert_eq!(&b[24..28], &RATE.to_le_bytes());
        assert_eq!(b.len(), 32044)
    }
}

#[test]
fn device_clocks_and_antiphase() {
    for rate in [44100, 48000] {
        let mut resampler = Resampler::new(rate, 2).unwrap();
        let mut samples = Vec::new();
        for frame in 0..rate + 1 {
            let t = frame as f32 / rate as f32;
            let signal = (std::f32::consts::PI * 16000. * t * t).sin();
            samples.extend(resampler.push(&[signal, -signal]).unwrap());
        }
        samples.extend(resampler.drain());
        assert_eq!(samples, vec![0.; 16001]);
        assert!(resampler.drain().is_none());
    }
}

#[test]
fn measure_mono_stopband() {
    for rate in [44100, 48000] {
        let gain = |hz: f64| {
            let input: Vec<_> = (0..rate)
                .map(|n| (std::f64::consts::TAU * hz * f64::from(n) / f64::from(rate)).sin() as f32)
                .collect();
            let output = Resampler::new(rate, 1).unwrap().push(&input).unwrap();
            (output.iter().map(|x| f64::from(*x).powi(2)).sum::<f64>() / 8000.).sqrt()
        };
        let db = 20. * (gain(12000.) / gain(1000.)).log10();
        eprintln!("{rate} Hz, 12 kHz vs 1 kHz: {db:.2} dB");
        assert!(db < -8.);
    }
}
