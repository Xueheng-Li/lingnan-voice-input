//! Exercise the production deadlines with loopback HTTP and a safe, isolated desktop.
use super::*;
use lingnan_core::insertion::Target;
use lingnan_platform::desktop::{Surface, channel};
use std::sync::{Arc, Mutex};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

const SAFE: Target = Target {
    pid: 1,
    window: 2,
    focus: 3,
};

#[derive(Clone, Default)]
struct Editor(Arc<Mutex<Vec<String>>>);
impl Desktop for Editor {
    fn target(&self) -> Bound {
        Ok(SAFE)
    }

    fn insert(&self, bound: Bound, text: &str) -> Bound {
        assert_eq!(bound, self.target());
        self.0.lock().unwrap().push(text.into());
        bound
    }

    fn enter(&self, _: Bound) -> Bound {
        panic!("auto-send is off")
    }
}

fn capture(
    id: u64,
    fence: Fence,
    _: Settings,
    early: Option<String>,
    _: bool,
) -> Receiver<Result<Audio>> {
    let (tx, rx) = tokio::sync::mpsc::channel(4);
    if early.is_some() {
        tx.try_send(Ok(Audio::Ready("fixture".into()))).unwrap();
        tx.try_send(Ok(Audio::Segment(vec![0; 44], Ok(SAFE), false)))
            .unwrap();
    } else {
        fence.capture_stop(id, || Ok(SAFE));
    }
    tokio::spawn(async move {
        fence.stopped(id).await.unwrap();
        tx.send(Ok(Audio::Segment(vec![0; 44], Ok(SAFE), true)))
            .await
            .unwrap();
        tx.send(Ok(Audio::Done(0))).await.unwrap();
    });
    rx
}

async fn request(server: &TcpListener, suffix: &[u8]) -> TcpStream {
    let (mut socket, _) = server.accept().await.unwrap();
    let mut bytes = vec![];
    while !bytes.ends_with(suffix) {
        assert_ne!(socket.read_buf(&mut bytes).await.unwrap(), 0);
    }
    socket
}

async fn reply(mut socket: TcpStream, body: &str) {
    let response = format!(
        "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    socket.write_all(response.as_bytes()).await.unwrap();
}

async fn check_delivery(early: bool) {
    let (events, mut rx, fence) = channel();
    let _lease = events.attach(Surface::ControlWindow);
    events.emit(Event::Toggle);
    let mut ui = Ui {
        gui: None,
        capture,
        recover_local: false,
        fence: fence.clone(),
        tray: tokio::sync::watch::channel(Default::default()).0,
        status: tokio::sync::watch::channel(String::new()).0,
        clipboard: Clipboard::default(),
        stdout: false,
        cards: Cards::default(),
    };
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", server.local_addr().unwrap());
    let api = Asr::new(&url, None).unwrap();
    let cfg = Config {
        auto_polish: true,
        llm_base_url: url,
        llm_model: "test".into(),
        copy_full_text: true,
        input_uid: early.then(|| "early".into()),
        ..Default::default()
    };
    let responder = async {
        reply(
            request(&server, b"--\r\n").await,
            r#"{"text":"嗯，今天下午三点开会"}"#,
        )
        .await;
        let mut hanging = request(&server, b"}").await;
        if early {
            // Stop only after the first LLM request is on the wire. The ready
            // tail must stay queued behind it until fallback releases both.
            assert!(fence.stop(1).is_none());
            fence.capture_stop(1, || Ok(SAFE));
            reply(
                request(&server, b"--\r\n").await,
                r#"{"text":"请大家准时参加"}"#,
            )
            .await;
            reply(
                request(&server, b"}").await,
                r#"{"choices":[{"message":{"content":"请大家准时参加。"}}]}"#,
            )
            .await;
        }
        let (_, at) = fence.stop(1).unwrap();
        let mut buf = [0; 1];
        assert!(matches!(hanging.read(&mut buf).await, Ok(0) | Err(_)));
        assert!(at.elapsed() < AUTO_INSERT_WINDOW - Editor::default().delivery_timeout());
    };
    let editor = Editor::default();
    let mut copies = vec![];
    let mut recovery = SessionCard::default();
    let work = run_inner(
        (1, false, &mut recovery),
        &cfg,
        (&api, None),
        &mut ui,
        &mut rx,
        None,
        (
            || editor.clone(),
            |_, text| {
                copies.push(text.to_owned());
                true
            },
        ),
    );
    let (result, ()) =
        tokio::time::timeout(AUTO_INSERT_WINDOW, async { tokio::join!(work, responder) })
            .await
            .unwrap();
    assert!(!result.unwrap());
    let mut expected = vec!["今天下午三点开会"];
    if early {
        expected.push("请大家准时参加。");
    }
    assert_eq!(*editor.0.lock().unwrap(), expected);
    assert_eq!(copies, [expected.concat()]);
    assert_eq!(ui.cards.recent_count(), 0);
}

#[tokio::test]
async fn stalled_polish_preserves_tail_and_ordered_delivery() {
    if in_fixture_process(
        "live::refinement_tests::stalled_polish_preserves_tail_and_ordered_delivery",
    ) {
        tokio::join!(check_delivery(false), check_delivery(true));
    }
}

#[tokio::test]
async fn spent_budget_skips_credential_lookup() {
    let (events, _rx, fence) = channel();
    events.emit(Event::Toggle);
    fence.capture_stop(1, || Ok(SAFE));
    let session = SessionRefiner {
        config: Config::default(),
        client: tokio::sync::OnceCell::new(),
        stop_budget: Some(Duration::ZERO),
    };
    let original = "今天下午三点开会";
    assert_eq!(session.refine(&fence, 1, original.into()).await, original);
    assert!(!session.client.initialized());
}

#[test]
fn tray_marks_environment_key_address_changes_until_restart() {
    if !in_fixture_process(
        "live::refinement_tests::tray_marks_environment_key_address_changes_until_restart",
    ) {
        return;
    }
    use lingnan_platform::tray::State;
    let mut cfg = Config::default();
    let mut state = State::new(&cfg, None);
    assert!(!state.llm_restart_required);
    for address in ["https://example.org", "https://example.org/v1"] {
        cfg.llm_base_url = address.into();
        cfg.llm_model = "test".into();
        cfg.auto_polish = true;
        state.refresh(&cfg);
        assert!(state.polish && state.llm_configured && state.llm_restart_required);
        assert_eq!(state.polish_label(), "默认使用 AI 润色（重启后生效）");
        state = State::new(&cfg, None);
        assert!(state.polish && !state.llm_restart_required);
        assert_eq!(state.polish_label(), "默认使用 AI 润色");
    }
}
