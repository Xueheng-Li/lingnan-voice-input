use anyhow::Result;
use lingnan_core::{
    config::{Config, Mode},
    vad::*,
};

struct Fake(usize);
impl Probability for Fake {
    fn reset(&mut self) {}
    fn step(&mut self, _: &[f32; 512]) -> Result<f32> {
        if self.0 == usize::MAX {
            anyhow::bail!("model error")
        }
        let p = if self.0 > 0 { 1. } else { 0. };
        self.0 = self.0.saturating_sub(1);
        Ok(p)
    }
}
fn make(mode: Mode, seconds: f64, frames: usize) -> Pipeline {
    let c = Config {
        transcription_mode: mode,
        vad_silence_seconds: seconds,
        ..Config::default()
    };
    Pipeline::new(c.snapshot(false, false), Some(Box::new(Fake(frames))))
}
#[test]
fn standard_no_hard_cut() {
    for (s, n) in [(0.6, 19), (0.8, 25), (1.2, 38)] {
        let mut p = make(Mode::Standard, s, 700);
        assert!(p.push(&vec![0.02; 512 * 700]).is_empty());
        assert!(p.push(&vec![0.; 512 * (n - 1)]).is_empty());
        assert_eq!(p.push(&[0.; 512])[0].len(), 512 * (700 + n));
        assert!(p.finish().is_none())
    }
}
#[test]
fn caps_and_draft() {
    for (mode, count) in [(Mode::Realtime, 94), (Mode::Hybrid, 282)] {
        let mut p = make(mode, 0.8, 500);
        assert!(p.push(&vec![0.02; 512 * 38]).is_empty());
        assert!(p.draft(true).is_none());
        assert_eq!(p.draft(false).is_some(), mode == Mode::Hybrid);
        assert!(p.draft(false).is_none());
        assert_eq!(
            p.push(&vec![0.02; 512 * (count - 38)])[0].len(),
            512 * count
        );
        assert!(p.draft(false).is_none());
    }
}
#[test]
fn backlog_error_and_tail() {
    let mut p = make(Mode::Standard, 0.8, usize::MAX);
    p.push(&vec![0.2; 16000]);
    assert!(p.fell_back());
    let parts = p.push(&vec![0.; 40000]);
    assert_eq!(parts.len(), 1);
    assert_eq!(parts[0][0], 0.2);
    assert!(p.finish().is_none());
    let mut p = make(Mode::Realtime, 0.8, 1);
    p.backlog(32000);
    assert!(!p.fell_back());
    p.backlog(32001);
    assert!(p.fell_back());
    for (n, r, ok) in [(500, 0.03, false), (501, 0.003, true), (4000, 0.001, false)] {
        p.push(&vec![r; n]);
        assert_eq!(p.finish().is_some(), ok)
    }
}
#[test]
fn idle_and_bursts() {
    let mut p = make(Mode::Standard, 0.8, 7);
    assert!(p.push(&vec![0.; 512 * 50]).is_empty());
    assert_eq!(p.discarded, 1);
    p.push(&[0.1; 512]);
    assert!(p.finish().unwrap().len() <= 8704);
    // Short bursts inside the prefix keep silence below the trim threshold.
    // When the pause finally reaches 0.5 s the dropped region is already loud.
    struct Bursts(usize);
    impl Probability for Bursts {
        fn reset(&mut self) {
            self.0 = 0
        }
        fn step(&mut self, _: &[f32; 512]) -> Result<f32> {
            self.0 += 1;
            Ok(if self.0 <= 30 && self.0.is_multiple_of(5) {
                1.
            } else {
                0.
            })
        }
    }
    let mut p = Pipeline::new(
        Config::default().snapshot(false, false),
        Some(Box::new(Bursts(0))),
    );
    p.push(&vec![0.05; 512 * 30]);
    p.push(&vec![0.; 512 * 100]);
    assert!(p.finish().is_some())
}

#[test]
#[ignore = "requires local Silero 6.2.3 and ONNX Runtime"]
fn onnx_reference() -> Result<()> {
    let mut model = Silero::load(
        std::path::Path::new(&std::env::var("ORT_DYLIB_PATH")?),
        std::path::Path::new(&std::env::var("SILERO_MODEL")?),
    )?;
    for _ in 0..2 {
        model.reset();
        for (i, want) in [0.06613514, 0.02300903, 0.0046148, 0.0021649, 0.00191808]
            .into_iter()
            .enumerate()
        {
            let frame = std::array::from_fn(|j| (((i * 512 + j) % 73) as f32 - 36.) / 128.);
            assert!((model.step(&frame)? - want).abs() < 1e-5)
        }
    }
    Ok(())
}

#[test]
fn swift_recorder_trim_energy_guard() {
    for frames in [10, 20] {
        let mut p = make(Mode::Standard, 0.8, 0);
        p.push(&vec![0.05; 512 * frames]);
        p.push(&vec![0.; 512 * 40]);
        let tail = p.finish();
        if frames == 20 {
            assert_eq!(tail.unwrap().len(), 512 * 60)
        } else {
            assert!(tail.is_none())
        }
    }
}
#[test]
fn confirmed_weak_segments_and_mode_specific_silence() {
    for (mode, frames) in [(Mode::Realtime, 19), (Mode::Hybrid, 47)] {
        for (level, count) in [(0.004, 1), (0.001, 0)] {
            let mut p = make(mode, 1.2, 40);
            p.push(&vec![level; 40 * 512]);
            assert!(p.push(&vec![0.; (frames - 1) * 512]).is_empty());
            assert_eq!(p.push(&[0.; 512]).len(), count);
            assert_eq!(p.discarded, 1 - count)
        }
    }
}

#[test]
fn long_idle_and_transport_budget() {
    let mut p = Pipeline::new(Config::default().snapshot(false, false), None);
    p.push(&[0.1; 1024]);
    for _ in 0..301 {
        assert!(p.push(&[0.; 16000]).is_empty())
    }
    p.push(&[0.04; 16000]);
    let chunks = p.push(&[0.; 32000]);
    assert_eq!(chunks.len(), 1);
    assert!(chunks[0].len() <= 64000);
    let mut p = Pipeline::new(Config::default().snapshot(false, false), None);
    let mut parts = vec![];
    for _ in 0..300 {
        parts.extend(p.push(&[0.1; 16000]))
    }
    assert!(parts.is_empty() && p.nearing_limit());
    parts.extend(p.push(&[0.1; 16000]));
    parts.extend(p.finish());
    assert_eq!(parts.len(), 2);
    assert!(parts.iter().all(|c| c.len() <= 300 * 16000));
    assert_eq!(parts.concat(), vec![0.1; 301 * 16000]);
}

#[test]
fn transport_rejects_weak_prefix_even_at_partial_window() {
    for extra in [1, 512, 16000] {
        let mut p = make(Mode::Standard, 0.8, 10000);
        let data = vec![0.001; 300 * 16000 + extra];
        assert!(p.push(&data).is_empty());
        assert_eq!(p.discarded, 1);
        assert!(p.finish().is_none());
        let mut p = Pipeline::new(Config::default().snapshot(false, false), None);
        let mut data = vec![0.; 300 * 16000 + extra];
        for frame in data.chunks_mut(512).skip(10).step_by(46) {
            frame.fill(0.031)
        }
        assert!(p.push(&data).is_empty());
        assert_eq!(p.discarded, 1);
    }
}

#[test]
fn stationary_pre_roll_is_not_a_manual_segment() {
    for frames in [0, usize::MAX] {
        let mut p = make(Mode::Standard, 0.8, frames);
        let noise: Vec<_> = (0..80000)
            .map(|i| 0.004 * ((i as f32) * 1.71).sin())
            .collect();
        assert!(p.push(&noise).is_empty());
        assert!(p.finish().is_none());
        p.push(&noise);
        p.push(&[0.009; 1024]);
        assert!(p.finish().is_some());
    }
}

#[test]
fn unsegmented_speech_suppresses_silence_without_starting_failover() {
    use lingnan_core::session::{Notice, Phase, Session};
    for frames in [2000, usize::MAX] {
        let mut p = make(Mode::Standard, 0.8, frames);
        let mut s = Session::new(1, true);
        s.phase = Phase::Listening;
        for i in 1..=5 {
            assert!(p.push(&vec![0.05; 64000]).is_empty());
            assert!(p.speaking());
            s.input(i * 4000);
            assert_eq!(s.tick(i * 4000).notice, None);
            assert!(!s.fallback);
        }
        assert_eq!(s.tick(29000).notice, Some(Notice::Silent));
    }
}

#[test]
fn energy_preserves_full_low_gain_mandarin_and_rejects_white_noise() {
    let samples: Vec<_> = hound::WavReader::open(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../ios/Voice2TextiOSTests/Fixtures/vad_zh_speech_16k.wav"
    ))
    .unwrap()
    .into_samples::<i16>()
    .map(|v| f64::from(v.unwrap()))
    .collect();
    let rms = (samples.iter().map(|x| x * x).sum::<f64>() / samples.len() as f64).sqrt();
    for level in [0.005, 0.006, 0.008] {
        let weak: Vec<_> = samples.iter().map(|x| (x * level / rms) as f32).collect();
        for auto in [false, true] {
            let mut p = Pipeline::new(Config::default().snapshot(false, false), None);
            let mut parts = p.push(&weak);
            if auto {
                parts.extend(p.push(&[0.; 40000]));
                assert_eq!(parts.len(), 1);
            }
            parts.extend(p.finish());
            assert!(
                parts.concat().starts_with(&weak),
                "level={level}, auto={auto}"
            );
        }
    }
    for level in [0., 0.005, 0.006, 0.008, 0.02] {
        let mut seed = 17u32;
        let noise: Vec<_> = (0..samples.len())
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                (seed as i32 as f32 / i32::MAX as f32) * 3f32.sqrt() * level
            })
            .collect();
        let mut p = Pipeline::new(Config::default().snapshot(false, false), None);
        assert!(p.push(&noise).is_empty());
        assert!(p.finish().is_none(), "level={level}");
    }
}

#[test]
fn short_white_noise_and_noise_before_silence_stay_local() {
    let mut state = 17_u32;
    let mut random = || {
        state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        (f64::from(state) + 1.) / 4294967296.
    };
    let gaussian: Vec<_> = (0..80000)
        .map(|_| ((-2. * random().ln()).sqrt() * (std::f64::consts::TAU * random()).cos()) as f32)
        .collect();
    for level in [0.005, 0.006, 0.008] {
        let mut noise: Vec<_> = gaussian
            .iter()
            .map(|s| (s * level * 32768.).round() / 32768.)
            .collect();
        // Reproduce the correlated two-sample tail of the seed-17 PCM16
        // probe. The 510th zero completes an otherwise nearly silent frame.
        let scale = level / 0.008 / 32768.;
        noise[15872..15874].copy_from_slice(&[-54. * scale, -99. * scale]);
        for silence in [0, 509, 510, 1024] {
            let mut p = Pipeline::new(Config::default().snapshot(false, false), None);
            assert!(p.push(&noise[..15874]).is_empty());
            assert!(p.push(&vec![0.; silence]).is_empty());
            assert!(p.finish().is_none(), "rms={level} silence={silence}");
        }
        for len in [
            501, 512, 1023, 1024, 1600, 2048, 4096, 16000, 24000, 31744, 32000, 32512, 80000,
        ] {
            for silence in [0, 1, 511, 1024] {
                let mut p = Pipeline::new(Config::default().snapshot(false, false), None);
                assert!(p.push(&noise[..len]).is_empty());
                assert!(p.push(&vec![0.; silence]).is_empty());
                assert!(
                    p.finish().is_none(),
                    "rms={level} samples={len} silence={silence}"
                );
            }
        }
    }
}

fn quiet_mandarin(mut make_pipe: impl FnMut() -> Pipeline) {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../ios/Voice2TextiOSTests/Fixtures/vad_zh_speech_16k.wav"
    );
    let samples: Vec<_> = hound::WavReader::open(path)
        .unwrap()
        .into_samples::<i16>()
        .map(|v| f64::from(v.unwrap()))
        .collect();
    for (start, len) in [
        (19424, 4096),
        (19488, 4608),
        (19944, 5120),
        (19768, 6144),
        (44144, 8192),
    ] {
        let part = &samples[start..start + len];
        let level = (part.iter().map(|v| v * v).sum::<f64>() / len as f64).sqrt();
        let weak: Vec<_> = part
            .iter()
            .map(|v| (v * 120. / level).round() as f32 / 32767.)
            .collect();
        for floor in [0, 80000, 81536, 81537, 81600, 81919, 81920, 90000] {
            let mut pipe = make_pipe();
            if floor != 0 {
                let mut rng = 42u32;
                let noise: Vec<_> = (0..floor)
                    .map(|_| {
                        rng = rng.wrapping_mul(1664525).wrapping_add(1013904223);
                        ((rng % 361) as f32 - 180.) / 32768.
                    })
                    .collect();
                assert!(pipe.push(&noise).is_empty());
            }
            assert!(pipe.push(&weak).is_empty());
            assert!(
                pipe.finish().is_some_and(|tail| tail.ends_with(&weak)),
                "{len} samples, floor={floor}"
            );
        }
    }
}
#[test]
fn quiet_mandarin_survives_even_when_unconfirmed() {
    for frames in [0, usize::MAX] {
        quiet_mandarin(|| make(Mode::Standard, 0.8, frames));
    }
}
#[test]
#[ignore = "requires local Silero and ONNX Runtime"]
fn quiet_mandarin_real_silero() {
    quiet_mandarin(|| {
        let model = Silero::load(
            std::path::Path::new(&std::env::var("ORT_DYLIB_PATH").unwrap()),
            std::path::Path::new(&std::env::var("SILERO_MODEL").unwrap()),
        )
        .unwrap();
        Pipeline::new(
            Config::default().snapshot(false, false),
            Some(Box::new(model)),
        )
    });
}
