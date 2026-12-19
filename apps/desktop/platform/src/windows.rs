//! Bind native Edit controls by HWND and modern text fields by UI Automation.
mod automation;
use crate::desktop::{Desktop, Event, Events, Surface};
use automation::{Evidence, Probe};
use lingnan_core::insertion::{Bound, Reason, Target, check};
use std::{
    mem::size_of,
    ptr::{null, null_mut},
    time::Duration,
};
use windows_sys::Win32::{
    Foundation::*,
    Security::*,
    System::{StationsAndDesktops::*, Threading::*},
    UI::{Input::KeyboardAndMouse::*, Shell::*, WindowsAndMessaging::*},
};

pub struct Native;
struct Handle(HANDLE);
impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: only successful OpenProcess and OpenProcessToken handles are owned.
        unsafe {
            CloseHandle(self.0);
        }
    }
}
fn level(pid: u32) -> Result<u32, Reason> {
    // SAFETY: query into aligned storage. The label and SID are consumed before
    // that storage is released. No process memory is read or written.
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return Err(Reason::Unknown);
        }
        let process = Handle(process);
        let mut token = null_mut();
        if OpenProcessToken(process.0, TOKEN_QUERY, &mut token) == 0 {
            return Err(Reason::Unknown);
        }
        let token = Handle(token);
        let mut data = [0usize; 64];
        let mut n = 0;
        if GetTokenInformation(
            token.0,
            TokenIntegrityLevel,
            data.as_mut_ptr().cast(),
            size_of_val(&data) as u32,
            &mut n,
        ) == 0
        {
            return Err(Reason::Unknown);
        }
        let sid = (*data.as_ptr().cast::<TOKEN_MANDATORY_LABEL>()).Label.Sid;
        if sid.is_null() || IsValidSid(sid) == 0 {
            return Err(Reason::Unknown);
        }
        let index = (*GetSidSubAuthorityCount(sid))
            .checked_sub(1)
            .ok_or(Reason::Unknown)?;
        Ok(*GetSidSubAuthority(sid, index.into()))
    }
}
fn snapshot() -> Bound {
    // SAFETY: the desktop handle is borrowed, and the OS writes a BOOL and
    // GUITHREADINFO into initialized buffers of the requested sizes.
    unsafe {
        let mut active = 0i32;
        if GetUserObjectInformationW(
            GetThreadDesktop(GetCurrentThreadId()),
            UOI_IO,
            (&raw mut active).cast(),
            size_of_val(&active) as u32,
            null_mut(),
        ) == 0
            || active == 0
        {
            return Err(Reason::Unknown);
        }
        let window = GetForegroundWindow();
        let mut pid = 0;
        let thread = GetWindowThreadProcessId(window, &mut pid);
        let mut gui = GUITHREADINFO {
            cbSize: size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        let mut owner = 0;
        if window.is_null()
            || thread == 0
            || GetGUIThreadInfo(thread, &mut gui) == 0
            || gui.hwndActive != window
            || !crate::desktop::safe_gui_flags(gui.flags)
            || gui.hwndFocus.is_null()
            // WinUI Notepad hosts RichEditD2DPT on a different UI thread.
            // Require the foreground process and actual window tree instead.
            || GetWindowThreadProcessId(gui.hwndFocus, &mut owner) == 0
            || owner != pid
            || GetAncestor(gui.hwndFocus, GA_ROOT) != window
        {
            return Err(Reason::Unknown);
        }
        Ok(Target {
            pid,
            window: window as usize,
            focus: gui.hwndFocus as usize,
        })
    }
}

#[derive(Clone, Copy)]
struct Inspected {
    raw: Target,
    target: Target,
    classic: bool,
    rich_edit: bool,
    evidence: Evidence,
}

fn inspect(probe: Probe) -> Result<Inspected, Reason> {
    let raw = snapshot()?;
    let focus = raw.focus as HWND;
    // SAFETY: the class buffer length is in UTF-16 units. Treat a missing
    // class or failed style query as unknown rather than bypassing Edit checks.
    unsafe {
        if level(raw.pid)? > level(GetCurrentProcessId())? {
            return Err(Reason::Elevated);
        }
        let mut class = [0u16; 128];
        let n = GetClassNameW(focus, class.as_mut_ptr(), class.len() as i32);
        if n <= 0 {
            return Err(Reason::Unknown);
        }
        let class = String::from_utf16_lossy(&class[..n as usize]);
        let classic = class.eq_ignore_ascii_case("edit");
        let (target, evidence) = if classic {
            const EM_GETPASSWORDCHAR: u32 = 0x00d2;
            check_edit(GetWindowLongW(focus, GWL_STYLE), || {
                query(focus, EM_GETPASSWORDCHAR, 0, 0)
            })?;
            (raw, Evidence::None)
        } else {
            // Keep the opaque UIA token separate from real HWNDs. Only
            // classic controls may receive the Edit-specific messages below.
            let (focus, evidence) = automation::focus(raw.pid, raw.focus, probe)?;
            (Target { focus, ..raw }, evidence)
        };
        if snapshot()? != raw {
            return Err(Reason::Unknown);
        }
        Ok(Inspected {
            raw,
            target,
            classic,
            rich_edit: class.eq_ignore_ascii_case("RichEditD2DPT"),
            evidence,
        })
    }
}

fn foreground() -> Bound {
    inspect(Probe::Focus).map(|i| i.target)
}

fn check_edit(style: i32, mask: impl FnOnce() -> Result<usize, Reason>) -> Result<(), Reason> {
    if style == 0 {
        return Err(Reason::Unknown);
    }
    if style & ES_PASSWORD != 0 || mask()? != 0 {
        return Err(Reason::Secure);
    }
    if style & ES_READONLY != 0 {
        return Err(Reason::Unsupported);
    }
    Ok(())
}

#[test]
fn classic_password_precedes_read_only() {
    assert_eq!(check_edit(0, || panic!()), Err(Reason::Unknown));
    assert_eq!(
        check_edit(ES_PASSWORD | ES_READONLY, || panic!()),
        Err(Reason::Secure)
    );
    assert_eq!(check_edit(ES_READONLY, || Ok(42)), Err(Reason::Secure));
    assert_eq!(check_edit(ES_READONLY, || Ok(0)), Err(Reason::Unsupported));
    assert_eq!(
        check_edit(ES_MULTILINE, || Err(Reason::Unknown)),
        Err(Reason::Unknown)
    );
    assert_eq!(check_edit(ES_MULTILINE, || Ok(0)), Ok(()));
}

fn query(hwnd: HWND, message: u32, w: usize, l: isize) -> Result<usize, Reason> {
    let mut result = 0;
    // SAFETY: only standard system-marshalled messages below WM_USER are
    // used. The WM_GETTEXT destination is live for the synchronous call.
    if unsafe {
        SendMessageTimeoutW(
            hwnd,
            message,
            w,
            l,
            SMTO_ABORTIFHUNG | SMTO_BLOCK,
            75,
            &mut result,
        )
    } == 0
    {
        return Err(Reason::Unknown);
    }
    Ok(result)
}
fn read_edit(target: Target, focus: HWND, expected_len: Option<usize>) -> Result<Vec<u16>, Reason> {
    check(Ok(target), foreground())?;
    // After SendInput, the message pump may add characters between
    // WM_GETTEXTLENGTH and WM_GETTEXT. Take one snapshot per attempt,
    // with space for an extra unit to detect a longer matching prefix.
    let n = match expected_len {
        Some(n) => n,
        None => query(focus, WM_GETTEXTLENGTH, 0, 0)?,
    };
    if n >= 65535 {
        return Err(Reason::Unsupported);
    }
    edit_snapshot(n, expected_len.is_some(), |units| {
        query(focus, WM_GETTEXT, units.len(), units.as_mut_ptr() as isize)
    })
}
fn edit_snapshot(
    n: usize,
    verifying: bool,
    read: impl FnOnce(&mut [u16]) -> Result<usize, Reason>,
) -> Result<Vec<u16>, Reason> {
    let mut units = vec![0u16; n + 2];
    let copied = read(&mut units)?;
    if copied >= units.len() || (!verifying && copied != n) {
        return Err(Reason::Unknown);
    }
    units.truncate(copied);
    Ok(units)
}
#[test]
fn edit_snapshot_rejects_unstable_preflight_and_distinguishes_prefixes() {
    let partial = |buf: &mut [u16]| {
        buf[0] = 65;
        Ok(1)
    };
    assert_eq!(edit_snapshot(2, false, partial), Err(Reason::Unknown));
    assert_eq!(edit_snapshot(2, true, partial).unwrap(), [65]);
    let longer = edit_snapshot(2, true, |buf| {
        buf.copy_from_slice(&[65, 66, 67, 0]);
        Ok(3)
    })
    .unwrap();
    assert_ne!(longer, [65, 66]);
}
// A batch is one SendInput call. Never split a key pair or surrogate pair.
fn input_events(text: Option<&str>) -> Vec<INPUT> {
    let mut events = vec![];
    for code in text.unwrap_or("\r").encode_utf16() {
        for up in [0, KEYEVENTF_KEYUP] {
            let (vk, scan, flags) = if text.is_some() {
                (0, code, KEYEVENTF_UNICODE)
            } else {
                (VK_RETURN, 0, 0)
            };
            events.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: vk,
                        wScan: scan,
                        dwFlags: flags | up,
                        ..Default::default()
                    },
                },
            });
        }
    }
    events
}

#[test]
fn unicode_events_keep_utf16_order_and_never_turn_text_into_shortcuts() {
    let text = "岭南Qwen3-ASR012中文，😀".repeat(100);
    let units: Vec<_> = text.encode_utf16().collect();
    let events: Vec<_> = crate::desktop::rich_edit_batches(&text)
        .flat_map(|part| input_events(Some(part)))
        .collect();
    assert_eq!(events.len(), 2 * units.len());
    for (pair, unit) in events.as_chunks::<2>().0.iter().zip(units) {
        for (event, up) in pair.iter().zip([0, KEYEVENTF_KEYUP]) {
            assert_eq!(event.r#type, INPUT_KEYBOARD);
            // SAFETY: input_events initialized the keyboard member.
            let key = unsafe { event.Anonymous.ki };
            assert_eq!(
                (key.wVk, key.wScan, key.dwFlags),
                (0, unit, KEYEVENTF_UNICODE | up)
            );
        }
    }
}

fn send(
    bound: Bound,
    text: Option<&str>,
    valid: &(dyn Fn() -> bool + Sync),
    dispatched: &mut bool,
) -> Bound {
    let inspected = inspect(if text.is_some() {
        Probe::Anchor
    } else {
        Probe::Focus
    });
    let target = check(bound, inspected.map(|i| i.target))?;
    let inspected = inspected?;
    if text.is_some_and(|s| s.is_empty() || s.contains('\0')) {
        return Err(Reason::Unsupported);
    }
    let expected = if let (Some(text), true) = (text, inspected.classic) {
        let focus = inspected.raw.focus as HWND;
        let before = read_edit(target, focus, None)?;
        let range = query(focus, 0x00b0, 0, 0)?; // EM_GETSEL
        let limit = query(focus, 0x00d5, 0, 0)?; // EM_GETLIMITTEXT
        let expected = crate::desktop::expected_edit(
            before.clone(),
            range & 65535,
            (range >> 16) & 65535,
            limit,
            text,
        )
        .ok_or(Reason::Unsupported)?;
        if expected.len() >= 65535 || expected == before {
            return Err(Reason::Unsupported);
        }
        Some((focus, expected))
    } else {
        None
    };
    let mut dispatch = |part| -> Result<(), Reason> {
        let events = input_events(part);
        check(bound, foreground())?;
        // SAFETY: SendInput borrows this complete INPUT array for this call only.
        unsafe {
            if [VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN]
                .iter()
                .any(|v| GetAsyncKeyState(*v as i32) < 0)
            {
                return Err(Reason::Unsupported);
            }
            if !valid() {
                return Err(Reason::Unknown);
            }
            let n = SendInput(
                events.len() as u32,
                events.as_ptr(),
                size_of::<INPUT>() as i32,
            );
            crate::desktop::check_send_input(n, events.len(), dispatched)?;
        }
        Ok(())
    };
    if inspected.rich_edit
        && let Some(text) = text
    {
        let Evidence::Anchor(start) = inspected.evidence else {
            return Err(Reason::Unsupported);
        };
        let mut end = 0;
        for part in crate::desktop::rich_edit_batches(text) {
            dispatch(Some(part))?;
            end += part.len();
            let prefix = std::sync::Arc::<str>::from(&text[..end]);
            // Query immediately on the fast path. Retry only the observation,
            // never the keystrokes. Validate the entire prefix at every step.
            let mut attempts = 0;
            confirm_modern(inspected, valid, || {
                if attempts > 0 {
                    std::thread::sleep(Duration::from_millis(if attempts < 4 { 8 } else { 45 }));
                }
                attempts += 1;
                inspect(Probe::Match {
                    generation: target.focus,
                    start,
                    text: prefix.clone(),
                })
            })?;
        }
        return check(bound, foreground());
    }
    dispatch(text)?;
    if let Some((focus, expected)) = expected {
        // A busy Edit can take multiple message-pump turns. Retry only
        // the readback, within the caller's delivery deadline.
        for _ in 0..30 {
            if !valid() {
                return Err(Reason::Partial);
            }
            std::thread::sleep(Duration::from_millis(12));
            match read_edit(target, focus, Some(expected.len())) {
                Ok(actual) if actual == expected => return check(Ok(target), foreground()),
                Err(reason) => return Err(reason),
                _ => (),
            }
        }
        return Err(Reason::Partial);
    }
    let Some(text) = text else {
        return Ok(target);
    };
    let Evidence::Anchor(start) = inspected.evidence else {
        return Err(Reason::Partial);
    };
    let text: std::sync::Arc<str> = text.into();
    confirm_modern(inspected, valid, || {
        std::thread::sleep(Duration::from_millis(45));
        inspect(Probe::Match {
            generation: target.focus,
            start,
            text: text.clone(),
        })
    })?;
    check(bound, foreground())
}

fn confirm_modern(
    before: Inspected,
    valid: &dyn Fn() -> bool,
    mut observe: impl FnMut() -> Result<Inspected, Reason>,
) -> Bound {
    for _ in 0..24 {
        if !valid() {
            break;
        }
        let current = observe()?;
        // A browser may keep both HWNDs while changing the focused DOM node.
        // Retry observations only. A failed attempt remains dispatched.
        check(Ok(before.raw), Ok(current.raw))?;
        check(Ok(before.target), Ok(current.target))?;
        if current.evidence == Evidence::Matched && valid() {
            return Ok(before.target);
        }
    }
    Err(Reason::Partial)
}
#[test]
fn swallowed_truncated_and_retargeted_input_keeps_the_whole_card() {
    use lingnan_core::insertion::{Attempt, Transcript};
    let raw = Target {
        pid: 1,
        window: 2,
        focus: 3,
    };
    let before = Inspected {
        raw,
        target: Target { focus: 10, ..raw },
        classic: false,
        rich_edit: false,
        evidence: Evidence::Anchor(7),
    };
    let swallowed = Inspected {
        evidence: Evidence::None,
        ..before
    };
    let moved = Inspected {
        target: Target { focus: 11, ..raw },
        evidence: Evidence::Matched,
        ..before
    };
    for (after, reason) in [(swallowed, Reason::Partial), (moved, Reason::Changed)] {
        let result = confirm_modern(before, &|| true, || Ok(after));
        assert_eq!(result, Err(reason));
        let mut transcript = Transcript::default();
        let card = transcript
            .record_attempt(
                "完整文本",
                Attempt {
                    result,
                    dispatched: true,
                },
            )
            .unwrap();
        assert!(card.possible_prefix && transcript.uncertain());
        assert_eq!(card.text, "完整文本");
        assert_eq!(transcript.inserted, 0);
        assert!(transcript.last.is_none());
        assert_eq!(transcript.clipboard(true, false), None);
    }
    let mut frames = [
        swallowed,
        Inspected {
            evidence: Evidence::Matched,
            ..before
        },
    ]
    .into_iter();
    assert_eq!(
        confirm_modern(before, &|| true, || Ok(frames.next().unwrap())),
        Ok(before.target)
    );
}

impl Desktop for Native {
    fn deliver(
        &self,
        bound: Bound,
        text: &str,
        valid: &(dyn Fn() -> bool + Sync),
    ) -> lingnan_core::insertion::Attempt {
        let mut dispatched = false;
        let result = send(bound, Some(text), valid, &mut dispatched);
        lingnan_core::insertion::Attempt { result, dispatched }
    }
    fn guarded(
        &self,
        bound: Bound,
        text: Option<&str>,
        valid: &(dyn Fn() -> bool + Sync),
    ) -> Bound {
        if let Some(text) = text {
            let a = self.deliver(bound, text, valid);
            if a.unconfirmed() {
                Err(Reason::Partial)
            } else {
                a.result
            }
        } else {
            send(bound, None, valid, &mut false)
        }
    }
    fn target(&self) -> Bound {
        foreground()
    }
    fn insert(&self, bound: Bound, text: &str) -> Bound {
        self.guarded(bound, Some(text), &|| true)
    }
    fn enter(&self, bound: Bound) -> Bound {
        self.guarded(bound, None, &|| true)
    }
}
use crate::tray::{self, Row, icon::Icon};

fn popup(rows: Vec<Row>, events: &mut Vec<Event>) -> HMENU {
    // SAFETY: menu and submenus are local to the message thread. The parent
    // owns each successfully appended submenu. AppendMenuW copies strings.
    unsafe {
        let m = CreatePopupMenu();
        if m.is_null() {
            return m;
        }
        for row in rows {
            let (flags, id, label) = match row {
                Row::Separator => (MF_SEPARATOR, 0, String::new()),
                Row::Info(label) => (MF_GRAYED, 0, label),
                Row::Sub(label, children) => {
                    let child = popup(children, events);
                    if child.is_null() {
                        continue;
                    }
                    (MF_POPUP, child as usize, label)
                }
                Row::Action {
                    label,
                    checked,
                    enabled,
                    event,
                } => {
                    let mut flags = if enabled { MF_STRING } else { MF_GRAYED };
                    if checked == Some(true) {
                        flags |= MF_CHECKED;
                    }
                    events.push(event);
                    (flags, events.len(), label)
                }
            };
            let wide: Vec<_> = label.replace('&', "&&").encode_utf16().chain([0]).collect();
            if AppendMenuW(m, flags, id, wide.as_ptr()) == 0 && flags == MF_POPUP {
                DestroyMenu(id as HMENU);
            }
        }
        m
    }
}
#[test]
fn hotword_command_is_checked_only_from_saved_config() {
    for enabled in [false, true] {
        let config = lingnan_core::config::Config {
            hotword_enabled: enabled,
            ..Default::default()
        };
        let mut state = tray::State::new(&config, None);
        state.gui = true;
        for _ in 0..2 {
            let mut events = vec![];
            let handle = popup(state.menu("", None, false, false), &mut events);
            assert!(!handle.is_null());
            let index = events
                .iter()
                .position(|e| matches!(e, Event::Settings(true)))
                .unwrap();
            // SAFETY: popup created this live menu and assigned one-based IDs.
            let flags = unsafe {
                let flags = GetMenuState(handle, index as u32 + 1, MF_BYCOMMAND);
                DestroyMenu(handle);
                flags
            };
            assert_ne!(flags, u32::MAX);
            assert_eq!(flags & MF_CHECKED != 0, enabled);
            assert_eq!(flags & MF_GRAYED, 0);
        }
    }
}

fn menu(hwnd: HWND, rows: Vec<Row>) -> Option<Event> {
    let mut events = vec![];
    let m = popup(rows, &mut events);
    if m.is_null() {
        return None;
    }
    // SAFETY: TrackPopupMenu runs synchronously on the window owner thread.
    unsafe {
        let mut p = POINT::default();
        GetCursorPos(&mut p);
        let previous = GetForegroundWindow();
        SetForegroundWindow(hwnd);
        let selected = TrackPopupMenu(
            m,
            TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
            p.x,
            p.y,
            0,
            hwnd,
            null(),
        );
        PostMessageW(hwnd, WM_NULL, 0, 0);
        DestroyMenu(m);
        if GetForegroundWindow() == hwnd && !previous.is_null() {
            SetForegroundWindow(previous);
        }
        events.get((selected as usize).wrapping_sub(1)).copied()
    }
}

fn create_icon(frame: &[u8], n: i32) -> HICON {
    let aligned = tray::icon::aligned_dib(frame);
    // SAFETY: DWORD-aligned copy of the entire trusted DIB, alive through the call.
    unsafe {
        CreateIconFromResourceEx(
            aligned.as_ptr().cast(),
            frame.len() as u32,
            1,
            0x00030000,
            n,
            n,
            LR_DEFAULTCOLOR,
        )
    }
}

fn load_icon(icon: Icon) -> HICON {
    // SAFETY: read-only query, no pointer arguments.
    let n = unsafe { GetSystemMetrics(SM_CXSMICON) }.max(16);
    let (_, frame) = icon
        .frames()
        .min_by_key(|(size, _)| size.abs_diff(n as usize))
        .unwrap();
    create_icon(frame, n)
}
#[test]
fn windows_creates_and_releases_every_tray_frame() {
    for face in [
        Icon::Idle,
        Icon::Recording,
        Icon::Recovering,
        Icon::Processing,
    ] {
        for (size, dib) in face.frames() {
            let handle = create_icon(dib, size as i32);
            assert!(!handle.is_null(), "{face:?} {size}");
            // SAFETY: created without LR_SHARED, released once.
            assert_ne!(unsafe { DestroyIcon(handle) }, 0);
        }
    }
}

const TRAY_EVENT: u32 = WM_APP + 1;
// A posted RESTORE can be consumed by TrackPopupMenu's nested loop.
thread_local! { static RESTARTED:std::cell::Cell<bool>=const {std::cell::Cell::new(false)}; }
unsafe extern "system" fn tray_proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    // The shell can send as well as post messages. Defer the popup to the
    // pump so neither a shell call nor TrackPopupMenu re-enters our state.
    unsafe {
        if msg == WM_APP {
            PostMessageW(hwnd, TRAY_EVENT, w, l);
            return 0;
        }
        if msg >= 0xc000 && msg == RegisterWindowMessageW(windows_sys::w!("TaskbarCreated")) {
            RESTARTED.set(true);
            EndMenu();
            return 0;
        }
        DefWindowProcW(hwnd, msg, w, l)
    }
}
pub fn controls(
    tx: Events,
    key: char,
    status: tokio::sync::watch::Receiver<String>,
    mut state: tray::Updates,
) {
    automation::warm_up();
    // SAFETY: the thread owns the hidden top-level window, icons and hotkeys.
    std::thread::spawn(move || unsafe {
        let instance = windows_sys::Win32::System::LibraryLoader::GetModuleHandleW(null());
        let class = WNDCLASSW {
            lpfnWndProc: Some(tray_proc),
            hInstance: instance,
            lpszClassName: windows_sys::w!("Voice2Text.Tray"),
            ..Default::default()
        };
        RegisterClassW(&class);
        let hwnd = CreateWindowExW(
            WS_EX_TOOLWINDOW,
            class.lpszClassName,
            null(),
            WS_POPUP,
            0,
            0,
            0,
            0,
            null_mut(),
            null_mut(),
            instance,
            null(),
        );
        if hwnd.is_null() {
            eprintln!("无法创建托盘窗口");
            return;
        }
        let mut face = Icon::Idle;
        let mut icon = NOTIFYICONDATAW {
            cbSize: size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: hwnd,
            uID: 1,
            uFlags: NIF_MESSAGE | NIF_ICON | NIF_TIP,
            uCallbackMessage: WM_APP,
            hIcon: load_icon(face),
            ..Default::default()
        };
        for (v, c) in icon.szTip.iter_mut().zip(tray::NAME.encode_utf16()) {
            *v = c
        }
        let mut registration =
            tray::registration::Registration::new(&tx, std::time::Instant::now());
        let hotkey = RegisterHotKey(
            null_mut(),
            1,
            MOD_CONTROL | MOD_SHIFT | MOD_NOREPEAT,
            key as u32,
        ) != 0;
        let _key = hotkey.then(|| tx.attach(Surface::Hotkey));
        if !hotkey {
            eprintln!("热键冲突，请重绑或使用托盘")
        }
        let mut escape = false;
        let mut epoch = None;
        while !tx.is_closed() {
            let active = tx.active();
            if active.is_some() && active != epoch && !escape {
                escape = RegisterHotKey(null_mut(), 2, MOD_NOREPEAT, VK_ESCAPE.into()) != 0;
                if !escape {
                    eprintln!("Esc 注册失败，请使用托盘取消")
                }
            } else if active.is_none() && escape {
                UnregisterHotKey(null_mut(), 2);
                escape = false
            }
            epoch = active;
            let now = std::time::Instant::now();
            if RESTARTED.replace(false) {
                registration.restart(now);
            }
            let next = state.borrow_and_update().icon;
            let mut changed = false;
            if next != face || icon.hIcon.is_null() {
                let new = load_icon(next);
                if !new.is_null() {
                    if !icon.hIcon.is_null() {
                        DestroyIcon(icon.hIcon);
                    }
                    icon.hIcon = new;
                    face = next;
                    changed = true;
                }
            }
            registration.update(&tx, now, changed, |online| {
                !icon.hIcon.is_null()
                    && ((!online && Shell_NotifyIconW(NIM_ADD, &icon) != 0)
                        || Shell_NotifyIconW(NIM_MODIFY, &icon) != 0)
            });
            let mut msg = MSG::default();
            while !RESTARTED.get() && PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) != 0 {
                let event = match msg.message {
                    WM_HOTKEY if msg.wParam == 2 => Some(Event::Cancel),
                    WM_HOTKEY if msg.wParam == 1 => Some(Event::Toggle),
                    TRAY_EVENT if msg.hwnd == hwnd => match msg.lParam as u32 {
                        WM_LBUTTONUP => Some(Event::Toggle),
                        WM_RBUTTONUP => {
                            let epoch = tx.active();
                            let hint = hotkey.then(|| format!("Ctrl+Shift+{key}"));
                            let rows = state.borrow().menu(
                                &status.borrow(),
                                hint.as_deref(),
                                epoch.is_some(),
                                escape,
                            );
                            if escape {
                                UnregisterHotKey(null_mut(), 2);
                            }
                            let selected = menu(hwnd, rows);
                            if escape {
                                escape =
                                    RegisterHotKey(null_mut(), 2, MOD_NOREPEAT, VK_ESCAPE.into())
                                        != 0;
                            }
                            selected.filter(|e| {
                                !matches!(e, Event::Toggle | Event::Cancel) || tx.active() == epoch
                            })
                        }
                        WM_MBUTTONUP if state.borrow().gui => Some(Event::Review),
                        _ => None,
                    },
                    _ => {
                        TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                        None
                    }
                };
                if RESTARTED.get() {
                    break;
                }
                if let Some(e) = event {
                    if matches!(e, Event::Quit) {
                        // The main task may finish before the pump's next tick.
                        Shell_NotifyIconW(NIM_DELETE, &icon);
                    }
                    tx.emit(e);
                }
            }
            std::thread::sleep(Duration::from_millis(20))
        }
        if escape {
            UnregisterHotKey(null_mut(), 2);
        }
        UnregisterHotKey(null_mut(), 1);
        Shell_NotifyIconW(NIM_DELETE, &icon);
        DestroyIcon(icon.hIcon);
        DestroyWindow(hwnd);
        UnregisterClassW(class.lpszClassName, instance);
    });
}
