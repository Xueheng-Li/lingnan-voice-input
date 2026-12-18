//! Keep UI Automation proxies on a single windowless MTA thread. Only an
//! opaque focus generation leaves the thread, never a control's contents.
use super::Reason;
use std::{
    sync::{
        OnceLock,
        mpsc::{self, SyncSender},
    },
    time::Duration,
};
use windows::Win32::{
    System::{
        Com::*,
        Variant::{VARIANT, VT_BOOL},
    },
    UI::Accessibility::*,
};

type Focus = Result<usize, Reason>;
struct Request {
    pid: u32,
    hwnd: usize,
    reply: SyncSender<Focus>,
}

fn worker() -> &'static SyncSender<Request> {
    static WORKER: OnceLock<SyncSender<Request>> = OnceLock::new();
    WORKER.get_or_init(|| {
        let (tx, rx) = mpsc::sync_channel::<Request>(1);
        let _ = std::thread::Builder::new()
            .name("uia-focus".into())
            .spawn(move || {
                // SAFETY: this dedicated thread owns its COM initialization and
                // drops every client, cache and element before uninitializing.
                unsafe {
                    if CoInitializeEx(None, COINIT_MULTITHREADED).is_err() {
                        return;
                    }
                    let _ = serve(rx);
                    CoUninitialize();
                }
            });
        tx
    })
}

pub(super) fn warm_up() {
    worker();
}

pub(super) fn focus(pid: u32, hwnd: usize) -> Focus {
    let (reply, rx) = mpsc::sync_channel(1);
    worker()
        .try_send(Request { pid, hwnd, reply })
        .map_err(|_| Reason::Unknown)?;
    // A stuck provider must not block the hotkey or outlive the stop budget.
    rx.recv_timeout(Duration::from_millis(125))
        .unwrap_or(Err(Reason::Unknown))
}

fn serve(rx: mpsc::Receiver<Request>) -> windows::core::Result<()> {
    // SAFETY: use UIA only on its owning MTA thread. Each request builds a
    // fresh snapshot in one cross-process call, excluding Name and Value.
    unsafe {
        let client: IUIAutomation2 = CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)?;
        client.SetConnectionTimeout(100)?;
        client.SetTransactionTimeout(100)?;
        let cache = client.CreateCacheRequest()?;
        for property in [
            UIA_ProcessIdPropertyId,
            UIA_HasKeyboardFocusPropertyId,
            UIA_IsPasswordPropertyId,
            UIA_ControlTypePropertyId,
            UIA_IsEnabledPropertyId,
            UIA_ValueIsReadOnlyPropertyId,
            UIA_IsTextEditPatternAvailablePropertyId,
        ] {
            cache.AddProperty(property)?;
        }
        let mut previous: Option<(usize, IUIAutomationElement)> = None;
        // The supported Windows targets are 64-bit. Keep generations out of
        // the 32-bit USER handle range used for classic Edit controls.
        let mut generation = 1usize << 32;
        for request in rx {
            let result = (|| {
                let element = client
                    .GetFocusedElementBuildCache(&cache)
                    .map_err(|_| Reason::Unknown)?;
                validate(&element, request.pid)?;
                // Multiple DOM fields can share both the top-level and focus HWND.
                if !previous.as_ref().is_some_and(|(hwnd, old)| {
                    *hwnd == request.hwnd
                        && client
                            .CompareElements(old, &element)
                            .is_ok_and(|same| same.as_bool())
                }) {
                    generation = generation.checked_add(1).ok_or(Reason::Unknown)?;
                }
                previous = Some((request.hwnd, element));
                Ok(generation)
            })();
            if result.is_err() {
                previous = None;
            }
            let _ = request.reply.send(result);
        }
    }
    Ok(())
}

fn validate(element: &IUIAutomationElement, pid: u32) -> Result<(), Reason> {
    // SAFETY: the element is live on the UIA thread. Retrieve only cached
    // properties and refuse default values for unsupported booleans.
    unsafe {
        let property = |id| {
            element
                .GetCachedPropertyValueEx(id, true)
                .ok()
                .as_ref()
                .and_then(boolean)
        };
        let unknown = |_| Reason::Unknown;
        classify(
            element.CachedProcessId().map_err(unknown)? as u32 == pid
                && element.CachedHasKeyboardFocus().map_err(unknown)?.as_bool(),
            property(UIA_IsPasswordPropertyId),
            element.CachedControlType().map_err(unknown)?,
            element.CachedIsEnabled().map_err(unknown)?.as_bool(),
            property(UIA_ValueIsReadOnlyPropertyId),
            property(UIA_IsTextEditPatternAvailablePropertyId) == Some(true),
        )
    }
}

fn boolean(value: &VARIANT) -> Option<bool> {
    // Ignore UIA's default false for an unsupported password property.
    (value.vt() == VT_BOOL)
        .then(|| bool::try_from(value).ok())
        .flatten()
}

fn classify(
    focused: bool,
    password: Option<bool>,
    kind: UIA_CONTROLTYPE_ID,
    enabled: bool,
    read_only: Option<bool>,
    text_edit: bool,
) -> Result<(), Reason> {
    if !focused {
        return Err(Reason::Unknown);
    }
    match password {
        Some(true) => return Err(Reason::Secure),
        None => return Err(Reason::Unknown),
        Some(false) => {}
    }
    if !enabled || read_only == Some(true) {
        return Err(Reason::Unsupported);
    }
    if kind == UIA_EditControlTypeId || kind == UIA_DocumentControlTypeId || text_edit {
        return Ok(());
    }
    Err(Reason::Unknown)
}

#[test]
fn automation_requires_positive_password_and_focus_evidence() {
    assert_eq!(boolean(&VARIANT::default()), None);
    assert_eq!(boolean(&VARIANT::from(0i32)), None);
    assert_eq!(boolean(&VARIANT::from(false)), Some(false));
    for kind in [UIA_EditControlTypeId, UIA_DocumentControlTypeId] {
        let field =
            |focus, password, readonly| classify(focus, password, kind, true, readonly, false);
        assert_eq!(field(true, Some(false), None), Ok(()));
        assert_eq!(field(false, Some(false), None), Err(Reason::Unknown));
        assert_eq!(field(true, None, None), Err(Reason::Unknown));
        assert_eq!(field(true, Some(true), Some(true)), Err(Reason::Secure));
        assert_eq!(
            field(true, Some(false), Some(true)),
            Err(Reason::Unsupported)
        );
    }
    assert_eq!(
        classify(
            true,
            Some(false),
            UIA_ButtonControlTypeId,
            true,
            None,
            false
        ),
        Err(Reason::Unknown)
    );
}
