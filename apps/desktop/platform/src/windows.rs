//! Restrict automatic insertion to inspectable native Edit controls.
use crate::desktop::{Desktop, Event, Events, Surface};
use lingnan_core::insertion::{Bound, Reason, Target, check};
use std::{
    mem::size_of,
    ptr::{null, null_mut},
    time::Duration,
};
use windows_sys::Win32::{
    Foundation::*,
    Security::*,
    System::Threading::*,
    UI::{
        Input::{Ime::*, KeyboardAndMouse::*},
        Shell::*,
        WindowsAndMessaging::*,
    },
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
fn foreground() -> Bound {
    // SAFETY: all HWNDs come from the OS. All output buffers are local and
    // initialized with their actual byte or UTF-16 lengths.
    unsafe {
        let window = GetForegroundWindow();
        let mut pid = 0;
        let thread = GetWindowThreadProcessId(window, &mut pid);
        let mut gui = GUITHREADINFO {
            cbSize: size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        if window.is_null()
            || thread == 0
            || GetGUIThreadInfo(thread, &mut gui) == 0
            || gui.hwndActive != window
            || !crate::desktop::safe_gui_flags(gui.flags)
        {
            return Err(Reason::Unknown);
        }
        let focus = gui.hwndFocus;
        let mut owner = 0;
        if focus.is_null() || GetWindowThreadProcessId(focus, &mut owner) != thread || owner != pid
        {
            return Err(Reason::Unknown);
        }
        let mut class = [0u16; 128];
        let n = GetClassNameW(focus, class.as_mut_ptr(), 128);
        if !String::from_utf16_lossy(&class[..n as usize]).eq_ignore_ascii_case("edit") {
            return Err(Reason::Unknown);
        }
        let style = GetWindowLongW(focus, GWL_STYLE);
        if style == 0 {
            return Err(Reason::Unknown);
        }
        if style & ES_PASSWORD != 0 {
            return Err(Reason::Secure);
        }
        // UIPI can block even EM_GETPASSWORDCHAR. An elevated target
        // therefore remains private until the user explicitly copies.
        if level(pid)? > level(GetCurrentProcessId())? {
            return Err(Reason::Elevated);
        }
        const EM_GETPASSWORDCHAR: u32 = 0x00d2;
        if query(focus, EM_GETPASSWORDCHAR, 0, 0)? != 0 {
            return Err(Reason::Secure);
        }
        if style & ES_READONLY != 0 {
            return Err(Reason::Unsupported);
        }
        let busy = if pid == GetCurrentProcessId() {
            let im = ImmGetContext(focus);
            if im.is_null() {
                return Err(Reason::Unknown);
            }
            let composition = ImmGetCompositionStringW(im, GCS_COMPSTR, null_mut(), 0);
            let busy = ImmGetOpenStatus(im) != 0 || !matches!(composition, 0 | -1);
            ImmReleaseContext(focus, im);
            busy
        } else {
            // A foreign HIMC cannot be inspected directly. Ask the target
            // thread's default IME window and require a closed IME.
            const IMC_GETOPENSTATUS: usize = 0x0005;
            let ime = ImmGetDefaultIMEWnd(focus);
            let same_thread = !ime.is_null()
                && GetWindowThreadProcessId(ime, &mut owner) == thread
                && owner == pid;
            foreign_ime_busy(same_thread, || {
                query(ime, WM_IME_CONTROL, IMC_GETOPENSTATUS, 0)
            })?
        };
        if busy
            || GetForegroundWindow() != window
            || GetGUIThreadInfo(thread, &mut gui) == 0
            || gui.hwndFocus != focus
            || gui.hwndActive != window
            || !crate::desktop::safe_gui_flags(gui.flags)
        {
            return Err(Reason::Unknown);
        }
        Ok(Target {
            pid,
            window: window as usize,
            focus: focus as usize,
        })
    }
}
fn foreign_ime_busy(
    same_thread: bool,
    status: impl FnOnce() -> Result<usize, Reason>,
) -> Result<bool, Reason> {
    if !same_thread {
        return Err(Reason::Unknown);
    }
    Ok(status()? != 0)
}

#[test]
fn only_a_verified_closed_ime_permits_foreign_edit() {
    assert_eq!(
        foreign_ime_busy(false, || panic!("wrong owner")),
        Err(Reason::Unknown)
    );
    assert_eq!(
        foreign_ime_busy(true, || Err(Reason::Unknown)),
        Err(Reason::Unknown)
    );
    assert_eq!(foreign_ime_busy(true, || Ok(1)), Ok(true));
    assert_eq!(foreign_ime_busy(true, || Ok(0)), Ok(false));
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
fn read_edit(target: Target, expected_len: Option<usize>) -> Result<Vec<u16>, Reason> {
    check(Ok(target), foreground())?;
    let focus = target.focus as HWND;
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
fn send(
    bound: Bound,
    text: Option<&str>,
    valid: &(dyn Fn() -> bool + Sync),
    dispatched: &mut bool,
) -> Bound {
    let target = check(bound, foreground())?;
    let expected = if let Some(text) = text {
        let before = read_edit(target, None)?;
        let focus = target.focus as HWND;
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
        Some(expected)
    } else {
        None
    };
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
    let target = check(bound, foreground())?;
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
    if let Some(expected) = expected {
        // A busy Edit can take multiple message-pump turns. Retry only
        // the readback, within the caller's delivery deadline.
        for _ in 0..30 {
            if !valid() {
                return Err(Reason::Partial);
            }
            std::thread::sleep(Duration::from_millis(12));
            match read_edit(target, Some(expected.len())) {
                Ok(actual) if actual == expected => return check(Ok(target), foreground()),
                Err(reason) => return Err(reason),
                _ => (),
            }
        }
        return Err(Reason::Partial);
    }
    Ok(target)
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
fn menu(hwnd: HWND, status: &str, active: bool) -> Option<Event> {
    use crate::desktop::{MENU, available};
    // SAFETY: invoked on the owning message thread. TrackPopupMenu is
    // synchronous, strings live through AppendMenuW, and no menu is retained.
    unsafe {
        let m = CreatePopupMenu();
        if m.is_null() {
            return None;
        }
        let append = |flags, id, text: &str| {
            let wide: Vec<u16> = text.encode_utf16().chain([0]).collect();
            AppendMenuW(m, flags, id, wide.as_ptr());
        };
        append(MF_GRAYED, 0, &format!("状态：{status}"));
        for (index, &(label, event)) in MENU.iter().enumerate() {
            append(
                if available(event, active) {
                    MF_STRING
                } else {
                    MF_GRAYED
                },
                index + 1,
                label,
            );
        }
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
        MENU.get((selected as usize).wrapping_sub(1))
            .map(|row| row.1)
    }
}
pub fn controls(tx: Events, key: char, mut status: tokio::sync::watch::Receiver<String>) {
    // SAFETY: this thread creates, pumps and destroys its own hidden window.
    std::thread::spawn(move || unsafe {
        let class: Vec<_> = "STATIC\0".encode_utf16().collect();
        let hwnd = CreateWindowExW(
            0,
            class.as_ptr(),
            null(),
            0,
            0,
            0,
            0,
            0,
            null_mut(),
            null_mut(),
            null_mut(),
            null(),
        );
        let mut icon = NOTIFYICONDATAW {
            cbSize: size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: hwnd,
            uID: 1,
            uFlags: NIF_MESSAGE | NIF_ICON | NIF_TIP,
            uCallbackMessage: WM_APP,
            hIcon: LoadIconW(null_mut(), IDI_APPLICATION),
            ..Default::default()
        };
        for (v, c) in icon
            .szTip
            .iter_mut()
            .zip("Voice2Text 左键听写，右键菜单，中键查看未插入文字".encode_utf16())
        {
            *v = c
        }
        let tray = !hwnd.is_null() && Shell_NotifyIconW(NIM_ADD, &icon) != 0;
        let mut tray_lease = tray.then(|| tx.attach(Surface::Tray));
        if !tray {
            eprintln!("托盘不可用")
        }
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
        while !tx.is_closed() && (tray || hotkey) {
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
            if status.has_changed().unwrap_or(false) {
                let text = format!(
                    "Voice2Text · {}\n左键听写，右键菜单，中键查看未插入文字",
                    status.borrow_and_update().as_str()
                );
                icon.szTip.fill(0);
                for (v, c) in icon.szTip.iter_mut().take(127).zip(text.encode_utf16()) {
                    *v = c
                }
                if tray && Shell_NotifyIconW(NIM_MODIFY, &icon) == 0 {
                    tray_lease.take();
                }
            }
            let mut msg = MSG::default();
            while PeekMessageW(&mut msg, null_mut(), 0, 0, PM_REMOVE) != 0 {
                let event = match msg.message {
                    WM_HOTKEY if msg.wParam == 2 => Some(Event::Cancel),
                    WM_HOTKEY if msg.wParam == 1 => Some(Event::Toggle),
                    WM_APP if msg.hwnd == hwnd => match msg.lParam as u32 {
                        WM_LBUTTONUP => Some(Event::Toggle),
                        WM_RBUTTONUP => {
                            let label = status.borrow().clone();
                            menu(hwnd, &label, tx.active().is_some())
                        }
                        WM_MBUTTONUP => Some(Event::Copy),
                        _ => None,
                    },
                    _ => {
                        TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                        None
                    }
                };
                if let Some(e) = event {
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
        DestroyWindow(hwnd);
    });
}
