//! Physical audio and inference are isolated from controls and HTTP deadlines.
use anyhow::{Result, ensure};
use lingnan_core::{
    audio,
    config::Settings,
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
    Heartbeat,
    Recovering,
    Fallback,
    Long,
    Segment(Vec<u8>, Bound, bool),
    Done(usize),
}
type Output = Sender<Result<Audio>>;
fn send(tx: &Output, event: Audio) -> Result<()> {
    tx.blocking_send(Ok(event))
        .map_err(|_| anyhow::anyhow!("会话已结束"))
}

pub type Capture = fn(u64, Fence, Settings, Option<String>, bool) -> Receiver<Result<Audio>>;
pub fn start(
    id: u64,
    fence: Fence,
    settings: Settings,
    uid: Option<String>,
    stdout: bool,
) -> Receiver<Result<Audio>> {
    let (tx, rx) = mpsc::channel(16);
    std::thread::spawn(move || {
        if let Err(e) = record(id, fence.clone(), settings, uid, stdout, &tx) {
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
        send(tx, Audio::Fallback)?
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

fn retire(pipe: &mut Pipeline, chunk: Chunk, tx: &Output, fence: &Fence, id: u64) -> Result<bool> {
    feed(pipe, chunk, tx, || Err(Reason::Unknown))?;
    pipe.reset_stream();
    if !fence.valid(id) || tx.is_closed() {
        return Ok(true);
    }
    if fence.stop(id).is_some() {
        // A device switch cannot establish a new safe focus for the old samples.
        if let Some(tail) = pipe.finish() {
            send(
                tx,
                Audio::Segment(audio::wav(&tail)?, Err(Reason::Unknown), true),
            )?
        }
        send(tx, Audio::Done(pipe.discarded))?;
        return Ok(true);
    }
    Ok(false)
}
fn record(
    id: u64,
    fence: Fence,
    settings: Settings,
    uid: Option<String>,
    stdout: bool,
    tx: &Output,
) -> Result<()> {
    let mut pipe = super::pipeline(&settings)?;
    if !fence.valid(id) || tx.is_closed() {
        return Ok(());
    }
    if fence.stop(id).is_some() {
        return send(tx, Audio::Done(0));
    }
    let open = |previous| {
        Mic::start_if(uid.as_deref(), fence.clone(), id, previous, || {
            fence.valid(id) && fence.stop(id).is_none() && !tx.is_closed()
        })
    };
    let Some(mut mic) = open(None)? else {
        return send(tx, Audio::Done(0));
    };
    let mut recovering = false;
    let mut confirmed = false;
    let mut heartbeat = Instant::now();
    let mut probe = Instant::now();
    loop {
        if !fence.valid(id) || tx.is_closed() {
            return Ok(());
        }
        mic.check()?;
        let stop = fence.stop(id);
        if let Some((_, at)) = stop {
            // Freeze the target *before* any stream teardown. An old backlog has
            // no provable foreground, even if the current window is still writable.
            let chunk = mic.stop()?;
            let bound = fence.tail_target(id);
            let final_target =
                if at.saturating_duration_since(chunk.at) > Duration::from_millis(150) {
                    Err(Reason::Unknown)
                } else {
                    bound
                };
            feed(&mut pipe, chunk, tx, || final_target)?;
            if let Some(tail) = pipe.finish() {
                send(tx, Audio::Segment(audio::wav(&tail)?, final_target, true))?
            }
            return send(tx, Audio::Done(pipe.discarded));
        }
        let changed = if probe.elapsed() >= Duration::from_secs(1) {
            probe = Instant::now();
            mic.default_changed()
        } else {
            false
        };
        if changed {
            ensure!(!recovering, "录音不完整，恢复失败");
            send(tx, Audio::Recovering)?;
            recovering = true;
            let chunk = mic.stop()?;
            let previous = chunk.end;
            if retire(&mut pipe, chunk, tx, &fence, id)? {
                return Ok(());
            }
            let Some(new) = open(previous)? else {
                if fence.valid(id)
                    && let Some(tail) = pipe.finish()
                {
                    send(
                        tx,
                        Audio::Segment(audio::wav(&tail)?, Err(Reason::Unknown), true),
                    )?
                }
                return send(tx, Audio::Done(pipe.discarded));
            };
            mic = new;
            confirmed = false;
            continue;
        }
        if let Some(chunk) = mic.read()? {
            if !confirmed {
                confirmed = true;
                recovering = false;
                let name = if mic.fallback {
                    format!("系统默认 {}", mic.name)
                } else {
                    mic.name.clone()
                };
                send(tx, Audio::Ready(name))?;
            }
            if heartbeat.elapsed() >= Duration::from_millis(150) {
                send(tx, Audio::Heartbeat)?;
                heartbeat = Instant::now()
            }
            feed(&mut pipe, chunk, tx, || {
                if stdout {
                    Err(Reason::Unknown)
                } else {
                    fence.binding(id, || Native.target())
                }
            })?;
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
                end: None,
                samples,
                backlog: 0,
                at: Instant::now(),
            }
        };
        if stop {
            fence.capture_stop(1, || Err(Reason::Unknown))
        }
        assert_eq!(
            retire(&mut pipe, chunk(44100, 0.1), &tx, &fence, 1).unwrap(),
            stop
        );
        if stop {
            let Audio::Segment(bytes, Err(Reason::Unknown), true) =
                audio.try_recv().unwrap().unwrap()
            else {
                panic!()
            };
            assert_eq!(bytes, audio::wav(&[0.1; 8000]).unwrap());
            assert!(matches!(audio.try_recv(), Ok(Ok(Audio::Done(0)))));
        } else {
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
