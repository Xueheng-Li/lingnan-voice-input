//! Physical audio and inference are isolated from controls and HTTP deadlines.
use anyhow::{Context, Result, ensure};
use lingnan_core::{
    audio,
    config::{Engine, Settings},
    insertion::{Bound, Reason},
    vad::Pipeline,
};
use lingnan_platform::{
    Native,
    capture::{Chunk, Mic},
    desktop::{Desktop, Fence},
};
use std::time::{Duration, Instant};
use tokio::sync::mpsc::{self, Receiver, Sender};

pub enum Audio {
    Ready(String),
    Heartbeat(f32, bool),
    Recovering,
    VadFallback(bool),
    Long,
    Segment(Vec<u8>, Bound, bool),
    Done(usize),
}
type Output = Sender<Result<Audio>>;
fn send(tx: &Output, event: Audio) -> Result<()> {
    tx.blocking_send(Ok(event))
        .map_err(|_| anyhow::anyhow!("会话已结束"))
}

// The recorder is the sole producer. Leave room for reliable events and
// remember speech until the consumer catches up, even if meter frames drop.
fn publish_meter(tx: &Output, level: f32, speech: &mut bool) {
    if tx.capacity() == tx.max_capacity()
        && tx.try_send(Ok(Audio::Heartbeat(level, *speech))).is_ok()
    {
        *speech = false;
    }
}

#[test]
fn stalled_consumer_does_not_block_meter_or_lose_speech() {
    let (tx, mut rx) = mpsc::channel(16);
    let mut speech = false;
    publish_meter(&tx, 0., &mut speech);
    speech = true;
    for _ in 0..100 {
        publish_meter(&tx, 0., &mut speech);
    }
    assert_eq!(rx.len(), 1);
    send(&tx, Audio::Long).unwrap();
    assert!(matches!(rx.try_recv(), Ok(Ok(Audio::Heartbeat(_, false)))));
    assert!(matches!(rx.try_recv(), Ok(Ok(Audio::Long))));
    publish_meter(&tx, 0.1, &mut speech);
    assert!(matches!(rx.try_recv(), Ok(Ok(Audio::Heartbeat(_, true)))));
    assert!(!speech);
}

pub type Capture = fn(u64, Fence, Settings, Option<String>, bool) -> Receiver<Result<Audio>>;
pub fn start(
    id: u64,
    fence: Fence,
    settings: Settings,
    uid: Option<String>,
    stdout: bool,
) -> Receiver<Result<Audio>> {
    start_with::<Mic>(id, fence, settings, uid, stdout)
}

trait Input: Sized {
    fn open(
        uid: Option<&str>,
        fence: Fence,
        id: u64,
        previous: Option<Instant>,
        active: impl Fn() -> bool,
    ) -> Result<Option<Self>>;
    fn check(&self) -> Result<()>;
    fn changed(&self) -> bool;
    fn read(&mut self) -> Result<Option<Chunk>>;
    fn stop(self) -> Result<Chunk>;
    fn label(&self) -> String;
}
impl Input for Mic {
    fn open(
        uid: Option<&str>,
        fence: Fence,
        id: u64,
        previous: Option<Instant>,
        active: impl Fn() -> bool,
    ) -> Result<Option<Self>> {
        Self::start_if(uid, fence, id, previous, active)
    }
    fn check(&self) -> Result<()> {
        Mic::check(self)
    }
    fn changed(&self) -> bool {
        self.default_changed()
    }
    fn read(&mut self) -> Result<Option<Chunk>> {
        Mic::read(self)
    }
    fn stop(self) -> Result<Chunk> {
        Mic::stop(self)
    }
    fn label(&self) -> String {
        if self.fallback {
            format!("系统默认 {}", self.name)
        } else {
            self.name.clone()
        }
    }
}

fn start_with<M: Input>(
    id: u64,
    fence: Fence,
    settings: Settings,
    uid: Option<String>,
    stdout: bool,
) -> Receiver<Result<Audio>> {
    let (tx, rx) = mpsc::channel(16);
    std::thread::spawn(move || {
        if let Err(e) = record::<M>(id, fence.clone(), settings, uid, stdout, &tx) {
            eprintln!("录音中断 {e:#}\r");
            fence.interrupt(id, "录音不完整，请检查麦克风并重新开始");
            let _ = tx.blocking_send(Err(e));
        }
    });
    rx
}
fn bind(at: Instant, target: Bound) -> Bound {
    if target != Err(Reason::Secure) && at.elapsed() > Duration::from_millis(150) {
        Err(Reason::Unknown)
    } else {
        target
    }
}
pub(super) fn feed(
    pipe: &mut Pipeline,
    chunk: Chunk,
    tx: &Output,
    snapshot: impl FnOnce() -> Bound,
) -> Result<()> {
    let before = pipe.fell_back();
    let near_limit = pipe.nearing_limit();
    pipe.backlog(chunk.backlog);
    let parts = pipe.push(&chunk.samples);
    if !before && pipe.fell_back() {
        send(tx, Audio::VadFallback(true))?
    }
    if !near_limit && pipe.nearing_limit() {
        send(tx, Audio::Long)?
    }
    if parts.is_empty() {
        return Ok(());
    }
    let bound = bind(chunk.at, snapshot());
    for samples in parts {
        send(tx, Audio::Segment(audio::wav(&samples)?, bound, false))?;
    }
    Ok(())
}

/// Delay processing any audio drained from the retiring stream until the
/// gap is validated. Even feed() can emit completed automatic segments.
fn resume(
    pipe: &mut Pipeline,
    old: Chunk,
    first: Option<Instant>,
    tx: &Output,
    fence: &Fence,
    id: u64,
) -> Result<()> {
    fence.finish_recovery(id, first)?;
    feed(pipe, old, tx, || Err(Reason::Unknown))?;
    pipe.reset_stream();
    Ok(())
}

fn finish(
    pipe: &mut Pipeline,
    retired: Option<Chunk>,
    drain: Option<Chunk>,
    tx: &Output,
    fence: &Fence,
    id: u64,
) -> Result<()> {
    if !fence.valid(id) || tx.is_closed() {
        return Ok(());
    }
    let (_, cutoff) = fence.stop(id).context("录音不完整，缺少停止时间")?;
    let target = if let Some(old) = retired {
        let first = drain
            .as_ref()
            .filter(|c| !c.samples.is_empty())
            .map(|c| c.at);
        resume(pipe, old, first, tx, fence, id)?;
        // Never rebind audio held across a device switch to the stop window.
        Err(Reason::Unknown)
    } else if drain
        .as_ref()
        .is_some_and(|c| cutoff.saturating_duration_since(c.at) <= Duration::from_millis(150))
    {
        fence.tail_target(id)
    } else {
        Err(Reason::Unknown)
    };
    if let Some(chunk) = drain {
        feed(pipe, chunk, tx, || target)?
    }
    if let Some(tail) = pipe.finish() {
        send(tx, Audio::Segment(audio::wav(&tail)?, target, true))?
    }
    send(tx, Audio::Done(pipe.discarded))
}
fn record<M: Input>(
    id: u64,
    fence: Fence,
    settings: Settings,
    uid: Option<String>,
    stdout: bool,
    tx: &Output,
) -> Result<()> {
    let mut pipe = super::pipeline(&settings)?;
    if settings.engine == Engine::Silero {
        send(tx, Audio::VadFallback(pipe.fell_back()))?;
    }
    if !fence.valid(id) || tx.is_closed() {
        return Ok(());
    }
    if fence.stop(id).is_some() {
        return send(tx, Audio::Done(0));
    }
    let open = |previous| {
        M::open(uid.as_deref(), fence.clone(), id, previous, || {
            fence.valid(id) && fence.stop(id).is_none() && !tx.is_closed()
        })
    };
    let Some(mut mic) = open(None)? else {
        return send(tx, Audio::Done(0));
    };
    let mut retired = None;
    let mut confirmed = false;
    let mut speech = false;
    let mut heartbeat = Instant::now();
    let mut probe = Instant::now();
    loop {
        if !fence.valid(id) || tx.is_closed() {
            return Ok(());
        }
        mic.check()?;
        if fence.stop(id).is_some() {
            return finish(&mut pipe, retired, Some(mic.stop()?), tx, &fence, id);
        }
        fence.watch_recovery(id);
        if !fence.valid(id) {
            return Ok(());
        }
        let changed = if probe.elapsed() >= Duration::from_secs(1) {
            probe = Instant::now();
            mic.changed()
        } else {
            false
        };
        if changed {
            ensure!(retired.is_none(), "录音不完整，恢复失败");
            send(tx, Audio::Recovering)?;
            let old = mic.stop()?;
            let previous = old.end.context("录音不完整，无法确认旧设备末块时间")?;
            fence.begin_recovery(id, previous);
            retired = Some(old);
            if fence.stop(id).is_some() {
                return finish(&mut pipe, retired, None, tx, &fence, id);
            }
            let Some(new) = open(Some(previous))? else {
                return finish(&mut pipe, retired, None, tx, &fence, id);
            };
            mic = new;
            confirmed = false;
            continue;
        }
        if let Some(chunk) = mic.read()? {
            if !confirmed {
                if let Some(old) = retired.take() {
                    resume(&mut pipe, old, Some(chunk.at), tx, &fence, id)?;
                }
                confirmed = true;
                send(tx, Audio::Ready(mic.label()))?;
            }
            let report = heartbeat.elapsed() >= Duration::from_millis(50);
            let level = if report {
                (chunk.samples.iter().map(|s| s * s).sum::<f32>()
                    / chunk.samples.len().max(1) as f32)
                    .sqrt()
            } else {
                0.
            };
            feed(&mut pipe, chunk, tx, || {
                if stdout {
                    Err(Reason::Unknown)
                } else {
                    fence.binding(id, || Native.target())
                }
            })?;
            speech |= pipe.speaking();
            if report {
                publish_meter(tx, level, &mut speech);
                heartbeat = Instant::now()
            }
        } else {
            std::thread::sleep(Duration::from_millis(4))
        }
    }
}

#[test]
fn delayed_audio_never_rebinds() {
    use lingnan_core::insertion::Target;
    let t = Ok(Target {
        pid: 1,
        window: 2,
        focus: 3,
    });
    assert_eq!(
        bind(Instant::now() - Duration::from_secs(1), t),
        Err(Reason::Unknown)
    );
    assert_eq!(
        bind(Instant::now(), Err(Reason::Secure)),
        Err(Reason::Secure)
    );
}

#[test]
fn stop_during_recovery_and_rate_change() {
    use lingnan_platform::desktop::{Event, channel};
    for stop in [true, false] {
        let (events, _rx, fence) = channel();
        events.emit(Event::Toggle);
        let (tx, mut audio) = mpsc::channel(8);
        let mut pipe = Pipeline::new(
            lingnan_core::config::Config::default().snapshot(false, false),
            None,
        );
        let chunk = |rate: u32, level: f32| {
            let mut converter = audio::Resampler::new(rate, 1).unwrap();
            let mut samples = converter.push(&vec![level; rate as usize / 2]).unwrap();
            samples.extend(converter.drain());
            Chunk {
                end: Some(Instant::now()),
                samples,
                backlog: 0,
                at: Instant::now(),
            }
        };
        let old = chunk(44100, 0.1);
        let end = old.end.unwrap();
        fence.begin_recovery(1, end);
        if stop {
            fence.capture_stop(1, || Err(Reason::Unknown));
            finish(&mut pipe, Some(old), None, &tx, &fence, 1).unwrap();
            let Audio::Segment(bytes, Err(Reason::Unknown), true) =
                audio.try_recv().unwrap().unwrap()
            else {
                panic!()
            };
            assert_eq!(bytes, audio::wav(&[0.1; 8000]).unwrap());
            assert!(matches!(audio.try_recv(), Ok(Ok(Audio::Done(0)))));
        } else {
            resume(&mut pipe, old, Some(end), &tx, &fence, 1).unwrap();
            feed(&mut pipe, chunk(48000, 0.2), &tx, || Err(Reason::Unknown)).unwrap();
            assert_eq!(
                pipe.finish().unwrap(),
                [vec![0.1; 8000], vec![0.2; 8000]].concat()
            );
        }
    }
}
#[test]
fn drained_segments_share_one_snapshot() {
    let (tx, mut audio) = mpsc::channel(8);
    let mut pipe = Pipeline::new(
        lingnan_core::config::Config::default().snapshot(false, false),
        None,
    );
    let samples = [vec![0.1; 16000], vec![0.; 48000]].concat().repeat(3);
    feed(
        &mut pipe,
        Chunk {
            end: None,
            samples,
            backlog: 0,
            at: Instant::now(),
        },
        &tx,
        || Err(Reason::Secure),
    )
    .unwrap();
    for _ in 0..3 {
        assert!(matches!(
            audio.try_recv(),
            Ok(Ok(Audio::Segment(
                _,
                Err(Reason::Secure | Reason::Unknown),
                false
            )))
        ));
    }
}

#[cfg(test)]
mod recovery {
    use super::*;
    use crate::live::{self, Ui};
    use lingnan_core::{
        asr::Asr,
        config::{Config, Engine},
        insertion::Target,
    };
    use lingnan_platform::desktop::{Event, Surface, channel};

    struct Device {
        fence: Fence,
        previous: Option<Instant>,
        scenario: String,
        read: bool,
    }
    fn stop(f: &Fence) {
        f.capture_stop(1, || {
            Ok(Target {
                pid: 1,
                window: 2,
                focus: 3,
            })
        })
    }
    impl Input for Device {
        fn open(
            uid: Option<&str>,
            fence: Fence,
            _: u64,
            previous: Option<Instant>,
            active: impl Fn() -> bool,
        ) -> Result<Option<Self>> {
            let scenario = uid.unwrap().to_owned();
            if previous.is_some() && scenario == "opening" {
                // Stop wins the race with open returning None.
                std::thread::sleep(Duration::from_millis(350));
                stop(&fence);
                assert!(!active());
                return Ok(None);
            }
            Ok(Some(Self {
                fence,
                previous,
                scenario,
                read: false,
            }))
        }
        fn label(&self) -> String {
            "mock".into()
        }
        fn changed(&self) -> bool {
            self.previous.is_none()
        }
        fn check(&self) -> Result<()> {
            Ok(())
        }
        fn read(&mut self) -> Result<Option<Chunk>> {
            if self.read {
                return Ok(None);
            }
            self.read = true;
            if let Some(end) = self.previous {
                if self.scenario == "empty" {
                    std::thread::sleep(Duration::from_millis(350));
                    stop(&self.fence);
                    return Ok(None);
                }
                stop(&self.fence);
                return Ok(Some(Chunk {
                    at: end,
                    end: Some(end),
                    samples: vec![0.2; 8000],
                    backlog: 0,
                }));
            }
            Ok(Some(Chunk {
                at: Instant::now(),
                end: None,
                samples: vec![0.1; 16000],
                backlog: 0,
            }))
        }
        fn stop(self) -> Result<Chunk> {
            let end = self.previous.unwrap_or_else(Instant::now);
            if self.scenario == "retiring" {
                std::thread::sleep(Duration::from_millis(120));
                stop(&self.fence);
            }
            // As in the native adapter, an empty drain has a recent 'at',
            // even when no sample was captured on the replacement device.
            Ok(Chunk {
                at: Instant::now(),
                end: Some(end),
                samples: vec![],
                backlog: 0,
            })
        }
    }
    async fn assert_rejected(scenario: &str) {
        let (events, mut commands, fence) = channel();
        let _surface = events.attach(Surface::Terminal);
        events.emit(Event::Toggle);
        assert!(matches!(
            commands.recv().await,
            Some(Event::Start(1, false))
        ));
        let mut ui = Ui {
            tray: tokio::sync::watch::channel(Default::default()).0,
            gui: None,
            fence: fence.clone(),
            capture: start_with::<Device>,
            recover_local: false,
            stdout: false,
            clipboard: Default::default(),
            cards: Default::default(),
            status: tokio::sync::watch::channel(String::new()).0,
        };
        let cfg = Config {
            input_uid: Some(scenario.into()),
            segmentation_engine: Engine::Energy,
            auto_send: true,
            copy_full_text: true,
            ..Default::default()
        };
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api = Asr::new(&format!("http://{}", server.local_addr().unwrap()), None).unwrap();
        tokio::select! {
            biased;
            _=server.accept()=>panic!("unexpected ASR upload during {scenario}"),
            result=live::run((1,false),&cfg,&api,None,&mut ui,&mut commands,None)=>assert!(result.is_err()),
            _=tokio::time::sleep(Duration::from_secs(5))=>panic!("recovery hung")
        }
        assert!(fence.fault(1).is_some() && !fence.commit(1));
        assert!(ui.cards.batch.is_empty());
        assert!(
            tokio::time::timeout(Duration::from_millis(50), server.accept())
                .await
                .is_err()
        );
    }
    #[tokio::test]
    async fn no_upload_when_stop_during_device_change() {
        tokio::join!(
            assert_rejected("retiring"),
            assert_rejected("opening"),
            assert_rejected("empty")
        );
    }
    #[test]
    fn confirmed_replacement_preserves_audio_exactly_once() {
        let (events, _rx, fence) = channel();
        events.emit(Event::Toggle);
        let cfg = Config {
            segmentation_engine: Engine::Energy,
            ..Default::default()
        };
        let mut audio = start_with::<Device>(
            1,
            fence.clone(),
            cfg.snapshot(false, false),
            Some("continuous".into()),
            true,
        );
        let mut segments = vec![];
        let mut ready = 0;
        while let Some(event) = audio.blocking_recv() {
            match event.unwrap() {
                Audio::Segment(wav, _, _) => segments.push(wav),
                Audio::Ready(_) => ready += 1,
                _ => (),
            }
        }
        assert!(fence.valid(1));
        assert_eq!(ready, 2);
        assert_eq!(
            segments,
            vec![audio::wav(&[vec![0.1; 16000], vec![0.2; 8000]].concat()).unwrap()]
        );
    }
}
