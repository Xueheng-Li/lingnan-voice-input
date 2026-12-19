//! DictationSegmentation.swift and AudioRecorder.swift. Durations are
//! integer sample counts, including the strict manual/automatic flush gates.
use crate::config::{Engine, Mode, Settings};
use anyhow::{Result, ensure};
use ort::{session::Session, value::Tensor};
use sha2::{Digest, Sha256};
use std::{path::Path, time::Instant};

pub const SILERO_SHA256: &str = "1a153a22f4509e292a94e67d6f9b85e8deb25b4988682b7e174c65279d8788e3";
pub trait Probability: Send {
    fn step(&mut self, frame: &[f32; 512]) -> Result<f32>;
    fn reset(&mut self);
}
/// ort rc.12's load-dynamic error constructor re-enters its OnceLock.
/// Resolve the C ABI independently and only publish a validated, pinned API.
fn install_runtime(path: &Path) -> Result<()> {
    use libloading::{Library, Symbol};
    use std::{ffi::CStr, sync::OnceLock};
    static RUNTIME: OnceLock<(std::path::PathBuf, Library)> = OnceLock::new();
    static INIT: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let path = path.canonicalize()?;
    let _guard = INIT
        .lock()
        .map_err(|_| anyhow::anyhow!("运行库初始化失败"))?;
    if let Some((loaded, _)) = RUNTIME.get() {
        ensure!(loaded == &path, "运行库已加载，请重启后切换");
        return Ok(());
    }
    // SAFETY: only a user-selected, trusted native library is accepted. GetApi
    // negotiates the exact table layout. Keep its code mapped for process lifetime.
    unsafe {
        #[cfg(windows)]
        let lib: Library = {
            use libloading::os::windows::{
                self, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR, LOAD_LIBRARY_SEARCH_SYSTEM32,
            };
            windows::Library::load_with_flags(
                &path,
                LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32,
            )?
            .into()
        };
        #[cfg(not(windows))]
        let lib = Library::new(&path)?;
        let get: Symbol<unsafe extern "system" fn() -> *const ort::sys::OrtApiBase> =
            lib.get(b"OrtGetApiBase")?;
        let base = get()
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("缺少 OrtApiBase"))?;
        let v = (base.GetVersionString)();
        ensure!(!v.is_null(), "缺少 ORT 版本");
        let version = CStr::from_ptr(v).to_str()?;
        let mut parts = version.split('.');
        ensure!(
            parts.next() == Some("1")
                && parts
                    .next()
                    .and_then(|n| n.parse::<u32>().ok())
                    .is_some_and(|n| n >= ort::MINOR_VERSION),
            "不兼容的 ORT 版本"
        );
        let api = (base.GetApi)(ort::MINOR_VERSION);
        ensure!(!api.is_null(), "运行库缺少所需的 ORT API");
        ensure!(ort::set_api(api.read()), "ORT API 已由其他组件设置");
        RUNTIME.get_or_init(|| (path, lib));
    }
    Ok(())
}
pub struct Silero {
    session: Session,
    history: [f32; 64],
    state: [f32; 256],
}
impl Silero {
    pub fn load(runtime: &Path, model: &Path) -> Result<Self> {
        let bytes = std::fs::read(model)?;
        ensure!(
            format!("{:x}", Sha256::digest(&bytes)) == SILERO_SHA256,
            "Silero 6.2.3 校验失败"
        );
        install_runtime(runtime)?;
        let session = Session::builder()?
            .with_intra_threads(1)
            .map_err(|e| anyhow::anyhow!("{}", e))?
            .commit_from_memory(&bytes)?;
        Ok(Self {
            session,
            history: [0.; 64],
            state: [0.; 256],
        })
    }
}
impl Probability for Silero {
    fn reset(&mut self) {
        self.state.fill(0.);
        self.history.fill(0.)
    }
    fn step(&mut self, frame: &[f32; 512]) -> Result<f32> {
        let x = [self.history.as_slice(), frame].concat();
        let outputs = self.session.run(ort::inputs![
        "input"=>Tensor::from_array(([1,576],x))?,
        "state"=>Tensor::from_array(([2,1,128],self.state.to_vec()))?,
        "sr"=>Tensor::from_array((Vec::<usize>::new(),vec![16000i64]))?
        ])?;
        let p = outputs[0].try_extract_tensor::<f32>()?.1[0];
        let state = outputs[1].try_extract_tensor::<f32>()?.1;
        ensure!(
            state.len() == 256 && (0.0..=1.0).contains(&p),
            "无效的 VAD 输出"
        );
        self.state.copy_from_slice(state);
        self.history.copy_from_slice(&frame[448..]);
        Ok(p)
    }
}
#[derive(Default)]
struct Activity {
    voiced: usize,
    quiet: usize,
    run: usize,
    bursts: usize,
    smooth: Option<f32>,
}
impl Activity {
    fn step(&mut self, raw: f32) {
        let p = self.smooth.map_or(raw, |prev| 0.35 * prev + 0.65 * raw);
        self.smooth = Some(p);
        if p >= 0.5 || self.voiced > 0 && p > 0.35 {
            self.run += 512;
            self.quiet = 0;
            if self.voiced > 0 {
                self.voiced += 512
            } else if self.run >= 4000 {
                self.voiced = self.run
            }
        } else {
            if self.run > 0 && self.voiced == 0 {
                self.bursts += 1
            }
            self.run = 0;
            self.quiet += 512
        }
    }
    fn commit(&self, mode: Mode, silence: usize) -> bool {
        self.voiced > 0
            && match mode {
                Mode::Standard => self.quiet >= silence * 16,
                Mode::Realtime => {
                    self.quiet >= usize::from(REALTIME_MS) * 16 || self.voiced >= 48000
                }
                Mode::Hybrid => self.quiet >= usize::from(HYBRID_MS) * 16 || self.voiced >= 144000,
            }
    }
}

/// Share the actual pause thresholds with the tray's runtime summary.
pub const ENERGY_STANDARD_MS: u16 = 1800;
pub const REALTIME_MS: u16 = 600;
pub const HYBRID_MS: u16 = 1500;

struct Energy {
    noise: f32,
    heard: bool,
    active: bool,
    activity: Activity,
}
impl Energy {
    fn floor(&self) -> f32 {
        (1.35 * self.noise).clamp(0.0018, 0.045)
    }
    fn onset(&self) -> f32 {
        (self.floor() * 1.35).max(0.003)
    }
    fn step(&mut self, rms: f32, mode: Mode, broadband: bool) {
        // Track quiet frames quickly and rising noise slowly. An uncorrelated
        // frame alone cannot start speech, even just after digital silence.
        if !self.active || broadband {
            self.noise += if rms < self.noise { 0.5 } else { 0.02 } * (rms - self.noise)
        }
        let prev = self.activity.smooth;
        let avg = if rms == 0. {
            0.
        } else {
            prev.map_or(rms, |a| a + 0.4 * (rms - a))
        };
        self.activity.smooth = Some(avg);
        let was = self.active;
        self.active = if was {
            avg >= self.floor()
        } else {
            // A few correlated samples followed by digital silence can
            // inherit a high average from noise. Require fresh onset energy.
            !broadband && rms.min(avg) > self.onset()
        };
        if self.active {
            self.heard = true;
            if prev.is_some() && (was || mode == Mode::Standard) {
                self.activity.voiced += 512
            }
            self.activity.quiet = 0;
        } else {
            self.activity.quiet += 512
        }
    }
    fn commit(&self, mode: Mode) -> bool {
        if !self.heard {
            return false;
        }
        match mode {
            Mode::Standard => {
                self.activity.voiced >= 8000
                    && self.activity.quiet >= usize::from(ENERGY_STANDARD_MS) * 16
            }
            Mode::Realtime => {
                self.activity.quiet >= usize::from(REALTIME_MS) * 16
                    || self.activity.voiced >= 48000
            }
            Mode::Hybrid => {
                self.activity.quiet >= usize::from(HYBRID_MS) * 16 || self.activity.voiced >= 144000
            }
        }
    }
    fn reset(&mut self) {
        self.activity = Activity::default();
        self.active = false;
        self.heard = false
    }
}
fn rms(frame: &[f32]) -> f32 {
    (frame.iter().map(|&x| f64::from(x).powi(2)).sum::<f64>() / frame.len().max(1) as f64).sqrt()
        as f32
}

const IDLE_LIMIT: usize = 16000;
const FRAME: usize = 512;

fn uncorrelated(frame: &[f32], level: f32) -> bool {
    let lag = frame.windows(2).map(|pair| pair[0] * pair[1]).sum::<f32>();
    lag.abs() < 0.30 * frame.len() as f32 * level * level
}

// Only unconfirmed manual tails reach this check. Inspect the actual
// retained samples, so a partial final frame and trailing digital silence
// cannot erase evidence of steady noise. A single voiced frame vetoes it.
fn stationary_noise(data: &[f32]) -> bool {
    let Some(first) = data.iter().position(|&v| v != 0.) else {
        return true;
    };
    let last = data.iter().rposition(|&v| v != 0.).unwrap();
    let sound = &data[first..=last];
    let baseline = rms(sound);
    let steady = |frame: &[f32]| {
        let level = rms(frame);
        (level - baseline).abs() <= 0.20 * baseline && uncorrelated(frame, level)
    };
    if sound.len() < 2 * FRAME {
        // Manual stop accepts as few as 501 samples. Compare two halves
        // when two full frames aren't available, excluding tiny impulses.
        let (a, b) = sound.split_at(sound.len() / 2);
        return a.len() >= 192 && steady(a) && steady(b);
    }
    // Overlap the last complete window instead of judging a few samples.
    sound
        .as_chunks::<FRAME>()
        .0
        .iter()
        .chain(sound.last_chunk::<FRAME>())
        .all(|frame| steady(frame))
}
pub struct Pipeline {
    settings: Settings,
    model: Option<Box<dyn Probability>>,
    speech: Activity,
    energy: Energy,
    buffer: Vec<f32>,
    pending: Vec<f32>,
    elapsed: f64,
    frames: usize,
    last_partial: usize,
    pub discarded: usize,
}
impl Pipeline {
    pub fn new(settings: Settings, model: Option<Box<dyn Probability>>) -> Self {
        let model = if settings.engine == Engine::Silero {
            model
        } else {
            None
        };
        Self {
            settings,
            model,
            speech: Activity::default(),
            energy: Energy {
                noise: 0.001,
                heard: false,
                active: false,
                activity: Activity::default(),
            },
            buffer: vec![],
            pending: vec![],
            elapsed: 0.,
            frames: 0,
            last_partial: 0,
            discarded: 0,
        }
    }
    /// Current frame only. A long utterance can precede its first ASR request by minutes.
    pub fn speaking(&self) -> bool {
        if self.model.is_some() {
            self.speech.voiced > 0 && self.speech.quiet == 0
        } else {
            self.energy.active
        }
    }
    pub fn nearing_limit(&self) -> bool {
        self.buffer.len() + self.pending.len() >= 290 * 16000
    }
    pub fn fell_back(&self) -> bool {
        self.settings.engine == Engine::Silero && self.model.is_none()
    }
    pub fn backlog(&mut self, samples: usize) {
        if samples > 32000 {
            self.model = None
        }
    }
    pub fn reset_stream(&mut self) {
        self.buffer.append(&mut self.pending);
        self.speech.smooth = None;
        if self.speech.voiced == 0 {
            self.speech.run = 0
        }
        if let Some(m) = &mut self.model {
            m.reset()
        }
    }
    pub fn push(&mut self, mut samples: &[f32]) -> Vec<Vec<f32>> {
        let mut segments = Vec::new();
        while !samples.is_empty() {
            let n = samples.len().min(FRAME - self.pending.len());
            self.pending.extend_from_slice(&samples[..n]);
            samples = &samples[n..];
            if self.pending.len() < FRAME {
                break;
            }
            let frame: &[f32; FRAME] = self.pending.as_slice().try_into().unwrap();
            let level = rms(frame);
            let broadband = uncorrelated(frame, level);
            self.energy.step(level, self.settings.mode, broadband);
            if let Some(model) = self.model.as_mut() {
                let start = Instant::now();
                let p = model.step(frame);
                self.frames += 1;
                self.elapsed += start.elapsed().as_secs_f64();
                if let Ok(raw) = p
                    && (self.frames * 512 < 48000 || self.elapsed <= self.frames as f64 * 0.016)
                {
                    self.speech.step(raw)
                } else {
                    self.model = None
                }
            }
            self.buffer.extend_from_slice(frame);
            self.pending.clear();
            let commit = if self.model.is_some() {
                self.trim_idle();
                self.speech
                    .commit(self.settings.mode, self.settings.silence_ms)
            } else {
                // Bound leading silence without discarding a recent weak tail.
                let abandoned =
                    self.energy.activity.voiced < 8000 && self.energy.activity.quiet >= 12 * 16000;
                if abandoned {
                    self.energy.reset()
                }
                if !self.energy.heard && self.buffer.len() > IDLE_LIMIT {
                    self.buffer.drain(..self.buffer.len() - 8192);
                }
                self.energy.commit(self.settings.mode)
            };
            // Transport boundary only: retain the final second and keep the
            // detector state, so a long utterance is not treated as a pause.
            self.transport(&mut segments);
            if commit && let Some(segment) = self.flush(false) {
                segments.push(segment)
            }
        }
        self.transport(&mut segments);
        segments
    }
    fn transport(&mut self, segments: &mut Vec<Vec<f32>>) {
        if self.buffer.len() + self.pending.len() <= 300 * 16000 {
            return;
        }
        let tail = self.buffer.split_off(299 * 16000);
        let prefix = std::mem::replace(&mut self.buffer, tail);
        self.last_partial = 0;
        if self.accepts(&prefix, false) {
            segments.push(prefix)
        } else {
            self.discarded += 1
        }
    }
    // Swift evaluates the energy guard over the candidate prefix only.
    fn trim_idle(&mut self) {
        if self.speech.voiced > 0
            || self.speech.run > 0
            || self.speech.quiet < 8000
            || self.buffer.len() <= 8192
        {
            return;
        }
        let drop = self.buffer.len() - 8192;
        if self.buffer.len() < 192000 {
            // Per-window evaluation can otherwise discard the first loud
            // window before the 0.4 s protection threshold can be reached.
            let loud = self.buffer[..drop]
                .chunks(512)
                .filter(|c| {
                    let level = rms(c);
                    level >= self.energy.onset() && !uncorrelated(c, level)
                })
                .map(<[f32]>::len)
                .sum::<usize>();
            if loud >= 6400 || (loud > 0 && drop < 6400) {
                return;
            }
        }
        self.buffer.drain(..drop);
        self.discarded += usize::from(std::mem::take(&mut self.speech.bursts) > 0);
        self.energy.reset()
    }
    /// Only for clients with a verifiable editable range. Commit takes priority.
    pub fn draft(&mut self, busy: bool) -> Option<&[f32]> {
        if self.settings.mode != Mode::Hybrid
            || busy
            || self.buffer.len() < self.last_partial + 19200
            || if self.model.is_some() {
                self.speech.voiced == 0
            } else {
                self.energy.activity.voiced == 0
            }
        {
            return None;
        }
        self.last_partial = self.buffer.len();
        Some(&self.buffer)
    }
    pub fn finish(&mut self) -> Option<Vec<f32>> {
        self.buffer.append(&mut self.pending);
        self.flush(true)
    }
    fn accepts(&self, data: &[f32], manual: bool) -> bool {
        let min = if manual || self.settings.mode == Mode::Standard {
            500
        } else {
            4800
        };
        // Relax the automatic gate for sustained low-gain speech, without
        // admitting isolated spikes in a long, otherwise silent buffer.
        let threshold =
            if manual || self.model.is_some() || self.energy.activity.voiced >= data.len() / 10 {
                0.002
            } else {
                0.005
            };
        let confirmed = if self.model.is_some() {
            self.speech.voiced > 0
        } else {
            self.energy.heard
        };
        (manual || confirmed)
            && data.len() > min
            && rms(data) > threshold
            && (confirmed || !stationary_noise(data))
    }
    fn flush(&mut self, manual: bool) -> Option<Vec<f32>> {
        let accept = self.accepts(&self.buffer, manual);
        self.speech = Activity {
            smooth: self.speech.smooth,
            ..Activity::default()
        };
        self.energy.reset();
        self.last_partial = 0;
        let data = std::mem::take(&mut self.buffer);
        if accept {
            Some(data)
        } else {
            self.discarded += usize::from(!data.is_empty());
            None
        }
    }
}

#[test]
fn runtime_load_errors_need_no_ort_api() {
    // Also exercised in CI on machines without Silero or an installed ORT.
    let exe = std::env::current_exe().unwrap();
    assert!(install_runtime(&exe.with_extension("missing-runtime")).is_err());
    assert!(install_runtime(&exe).is_err());
}

#[test]
fn strict_rms_boundaries() {
    struct Confirmed;
    impl Probability for Confirmed {
        fn step(&mut self, _: &[f32; 512]) -> Result<f32> {
            Ok(1.)
        }
        fn reset(&mut self) {}
    }
    for (silero, voiced, limit) in [
        (true, 16000, 0.002_f32),
        (false, 16000, 0.005_f32),
        (false, 512000, 0.002_f32),
    ] {
        let model = silero.then(|| Box::new(Confirmed) as Box<dyn Probability>);
        let mut p = Pipeline::new(
            crate::config::Config::default().snapshot(false, false),
            model,
        );
        assert!(!p.accepts(&[0.1; 8000], false));
        p.push(&vec![0.1; voiced]);
        for level in [limit.next_down(), limit, limit.next_up()] {
            assert_eq!(p.accepts(&vec![level; 4784000], false), level > limit);
        }
    }
}
