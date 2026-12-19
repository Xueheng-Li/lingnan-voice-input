//! Keep UI Automation proxies on a single windowless MTA thread. Only an
//! opaque generation, selection offset or match result leaves the thread.
use super::Reason;
use std::{
    sync::{
        Arc, OnceLock,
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

pub(super) enum Probe {
    Focus,
    Anchor,
    Match {
        generation: usize,
        start: usize,
        text: Arc<str>,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Evidence {
    None,
    Anchor(usize),
    Matched,
}

type Focus = Result<(usize, Evidence), Reason>;
struct Request {
    pid: u32,
    hwnd: usize,
    probe: Probe,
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

pub(super) fn focus(pid: u32, hwnd: usize, probe: Probe) -> Focus {
    let fast = matches!(probe, Probe::Focus);
    let (reply, rx) = mpsc::sync_channel(1);
    worker()
        .try_send(Request {
            pid,
            hwnd,
            probe,
            reply,
        })
        .map_err(|_| Reason::Unknown)?;
    // Keep hotkey snapshots within 150ms. Only delivery workers wait for
    // range queries on a control that may still be processing key events.
    rx.recv_timeout(Duration::from_millis(if fast { 125 } else { 600 }))
        .unwrap_or(Err(Reason::Unknown))
}

fn serve(rx: mpsc::Receiver<Request>) -> windows::core::Result<()> {
    // SAFETY: use UIA only on its owning MTA thread. Each request builds a
    // fresh snapshot in one cross-process call, excluding Name and Value.
    unsafe {
        let client: IUIAutomation2 = CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)?;
        client.SetConnectionTimeout(100)?;
        client.SetTransactionTimeout(400)?;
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
                validate(&client, &element, request.pid)?;
                // Multiple DOM fields can share both the top-level and focus HWND.
                if !previous.as_ref().is_some_and(|(hwnd, old)| {
                    *hwnd == request.hwnd
                        && client
                            .CompareElements(old, &element)
                            .is_ok_and(|same| same.as_bool())
                }) {
                    generation = generation.checked_add(1).ok_or(Reason::Unknown)?;
                }
                // Never pass the search term to a different field, even if
                // the browser reused the same PID and both HWNDs.
                let evidence = match request.probe {
                    Probe::Focus => Evidence::None,
                    Probe::Anchor => selection_range(&element)
                        .and_then(|range| offset(&range))
                        .map_or(Evidence::None, Evidence::Anchor),
                    Probe::Match {
                        generation: expected,
                        start,
                        text,
                    } if generation == expected && matches_insertion(&element, start, &text) => {
                        Evidence::Matched
                    }
                    _ => Evidence::None,
                };
                previous = Some((request.hwnd, element));
                Ok((generation, evidence))
            })();
            if result.is_err() {
                previous = None;
            }
            let _ = request.reply.send(result);
        }
    }
    Ok(())
}

fn validate(
    client: &IUIAutomation2,
    element: &IUIAutomationElement,
    pid: u32,
) -> Result<(), Reason> {
    // SAFETY: the element is live on the UIA thread. Retrieve only cached
    // properties and refuse default values for unsupported booleans.
    unsafe {
        let unknown = |_| Reason::Unknown;
        let property = |id| {
            let value = element
                .GetCachedPropertyValueEx(id, true)
                .map_err(unknown)?;
            if client.CheckNotSupported(&value).map_err(unknown)?.as_bool() {
                Ok(None)
            } else {
                boolean(&value).map(Some).ok_or(Reason::Unknown)
            }
        };
        classify(
            element.CachedProcessId().map_err(unknown)? as u32 == pid
                && element.CachedHasKeyboardFocus().map_err(unknown)?.as_bool(),
            property(UIA_IsPasswordPropertyId)?,
            element.CachedControlType().map_err(unknown)?,
            element.CachedIsEnabled().map_err(unknown)?.as_bool(),
            || {
                writable(property(UIA_ValueIsReadOnlyPropertyId), || {
                    let range = selection_range(element)?;
                    boolean(&range.GetAttributeValue(UIA_IsReadOnlyAttributeId).ok()?)
                })
            },
            property(UIA_IsTextEditPatternAvailablePropertyId)
                .ok()
                .flatten()
                == Some(true),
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
    writable: impl FnOnce() -> Result<(), Reason>,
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
    if !enabled {
        return Err(Reason::Unsupported);
    }
    if kind == UIA_EditControlTypeId || kind == UIA_DocumentControlTypeId || text_edit {
        return writable();
    }
    Err(Reason::Unknown)
}

// Only an explicit NotSupported permits a fallback. Never treat failed
// queries, mixed attributes or a missing selection as evidence of writability.
fn writable(
    value: Result<Option<bool>, Reason>,
    range: impl FnOnce() -> Option<bool>,
) -> Result<(), Reason> {
    match value?.or_else(range) {
        Some(false) => Ok(()),
        Some(true) => Err(Reason::Unsupported),
        None => Err(Reason::Unknown),
    }
}

fn selection_range(element: &IUIAutomationElement) -> Option<IUIAutomationTextRange> {
    // SAFETY: only use a single selection from this element's own pattern.
    unsafe {
        let pattern = element
            .GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId)
            .ok()?;
        let ranges = pattern.GetSelection().ok()?;
        if ranges.Length().ok()? != 1 {
            return None;
        }
        ranges.GetElement(0).ok()
    }
}

// Move only a local range endpoint, never the user's caret. A saturated
// distance is not a reliable anchor for a subsequent replacement.
fn offset(range: &IUIAutomationTextRange) -> Option<usize> {
    const MAX: i32 = 65536;
    // SAFETY: all ranges belong to the current UIA worker.
    let moved = unsafe {
        range.MoveEndpointByUnit(TextPatternRangeEndpoint_Start, TextUnit_Character, -MAX)
    }
    .ok()?;
    (-MAX < moved && moved <= 0).then(|| (-moved) as usize)
}

fn matches_insertion(element: &IUIAutomationElement, start: usize, text: &str) -> bool {
    let Some(range) = selection_range(element) else {
        return false;
    };
    // SAFETY: the range and its clone are local to this query. FindText asks
    // only for a match in the newly occupied span. No Value/GetText, document
    // scan, clipboard transfer or selection change is involved.
    unsafe {
        if range.CompareEndpoints(
            TextPatternRangeEndpoint_Start,
            &range,
            TextPatternRangeEndpoint_End,
        ) != Ok(0)
        {
            return false;
        }
        let Some(end) = range.Clone().ok().and_then(|copy| offset(&copy)) else {
            return false;
        };
        let Some(count) = advance(start, end, text) else {
            return false;
        };
        range.MoveEndpointByUnit(TextPatternRangeEndpoint_Start, TextUnit_Character, -count)
            == Ok(-count)
            && range
                .FindText(&windows::core::BSTR::from(text), false, false)
                .is_ok()
    }
}

fn advance(start: usize, end: usize, text: &str) -> Option<i32> {
    // RichEdit counts UTF-16 units, Chromium may count a surrogate pair as one.
    let delta = end.checked_sub(start)?;
    if delta == 0 || (delta != text.chars().count() && delta != text.encode_utf16().count()) {
        return None;
    }
    i32::try_from(delta).ok()
}

#[test]
fn caret_must_advance_over_all_inserted_units() {
    assert_eq!(advance(7, 7, "吞键"), None);
    assert_eq!(advance(7, 8, "截断"), None);
    assert_eq!(advance(7, 10, "多字"), None);
    assert_eq!(advance(7, 9, "中😀"), Some(2));
    assert_eq!(advance(7, 10, "中😀"), Some(3));
}

#[test]
fn document_requires_explicit_writable_value_or_selection() {
    let document = |value, range| {
        classify(
            true,
            Some(false),
            UIA_DocumentControlTypeId,
            true,
            || writable(value, || range),
            false,
        )
    };
    assert_eq!(document(Ok(None), None), Err(Reason::Unknown));
    assert_eq!(document(Ok(None), Some(true)), Err(Reason::Unsupported));
    assert_eq!(
        document(Ok(Some(true)), Some(false)),
        Err(Reason::Unsupported)
    );
    assert_eq!(
        document(Err(Reason::Unknown), Some(false)),
        Err(Reason::Unknown)
    );
    assert_eq!(document(Ok(Some(false)), None), Ok(()));
    assert_eq!(document(Ok(None), Some(false)), Ok(()));
}

#[test]
fn automation_requires_positive_password_and_focus_evidence() {
    assert_eq!(boolean(&VARIANT::default()), None);
    assert_eq!(boolean(&VARIANT::from(0i32)), None);
    assert_eq!(boolean(&VARIANT::from(false)), Some(false));
    for kind in [UIA_EditControlTypeId, UIA_DocumentControlTypeId] {
        let field = |focus, password, readonly| {
            classify(
                focus,
                password,
                kind,
                true,
                || writable(Ok(readonly), || None),
                false,
            )
        };
        assert_eq!(field(true, Some(false), Some(false)), Ok(()));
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
            || Ok(()),
            false
        ),
        Err(Reason::Unknown)
    );
}
