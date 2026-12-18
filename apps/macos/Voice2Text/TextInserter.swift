import Cocoa
import Carbon.HIToolbox

/// Round 3 (H1, the self/other-event命门): every CGEvent WE inject carries a private magic value in
/// its source `userData`. HotkeyManager's CGEventTap reads `.eventSourceUserData` and skips any event
/// stamped with this magic — so our own backspace/retype keystrokes never get mistaken for user
/// intervention (which would self-abort the hybrid provisional). The bias is always "judge ours,
/// never falsely delete the user's text": magic is a stable 64-bit constant with zero collision risk.
enum InjectionTag {
    /// "V2TX" + marker; any stable non-zero constant works (real hardware events read back 0).
    static let magic: Int64 = 0x5632_5458_494E_4A00
}

struct TextInserter {
    /// Build a CGEventSource tagged with `InjectionTag.magic`. The userData is set on the SOURCE and
    /// is inherited by every event that source creates, so it's readable back by downstream taps. All
    /// of our injection出口 (typeToken / pressDelete / pressReturn / insertText's Cmd+V) route through
    /// this so HotkeyManager can reliably tell "ours" from "the user's".
    static func makeTaggedSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = InjectionTag.magic
        return source
    }

    /// Type a token chunk directly at the current cursor using Unicode keyboard events.
    /// Used for streaming AI polish (typing effect, no clipboard involvement).
    /// NOTE: Not suitable for Electron apps (VSCode, Slack) — they use Chromium event handling
    /// that may ignore CGEvent Unicode injection; clipboard paste is more reliable for those apps.
    static func typeToken(_ text: String) {
        guard !text.isEmpty else { return }
        let source = makeTaggedSource()
        let allChars = Array(text.utf16)
        // keyboardSetUnicodeString has a 20 UTF-16 code unit limit — chunk accordingly
        let chunkSize = 20
        var offset = 0
        while offset < allChars.count {
            var end = min(offset + chunkSize, allChars.count)
            // Don't split a UTF-16 surrogate pair: if the last unit is a high surrogate, step back one
            if end < allChars.count {
                let lastUnit = allChars[end - 1]
                if lastUnit >= 0xD800 && lastUnit <= 0xDBFF { end -= 1 }
            }
            let chunk = Array(allChars[offset..<end])
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
            keyDown?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            keyDown?.post(tap: .cghidEventTap)
            // keyUp: release key state (no unicodeString — keyUp is a key release, not a char event)
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            keyUp?.post(tap: .cghidEventTap)
            offset = end
        }
    }

    /// Paste `text` at the cursor via the clipboard, then restore the user's previous clipboard —
    /// but only if nobody wrote to the clipboard after us (P3, D7: a copy the user makes during the
    /// 300 ms window, e.g. from the fallback card, must win). Runs synchronously inside the insertion
    /// queue transaction; the restore must NEVER become asynchronous (that is what guarantees no late
    /// restore after `finalizeSessionClipboard`).
    static func insertText(
        _ text: String,
        shouldPressReturnAfterInsert: Bool = false,
        pasteboard: PasteboardAccess = SystemPasteboard.shared,
        postPaste: () -> Void = TextInserter.postCommandV,
        sleep: (useconds_t) -> Void = { usleep($0) },
        pressReturn: () -> Void = TextInserter.pressReturn
    ) {
        guard !text.isEmpty else { return }

        // 1. Save current clipboard content
        let oldContents = pasteboard.readString()

        // 2. Set new text to clipboard (remember the change count our write produced)
        let ourChangeCount = pasteboard.writeString(text)

        // 3. Small delay for clipboard to settle
        sleep(50_000) // 50ms

        // 4. Simulate Cmd+V (tagged so the tap can self-filter both keyDown + keyUp)
        postPaste()

        // 5. Wait for paste to complete
        sleep(300_000) // 300ms

        // 6. Restore old clipboard content — only when the clipboard is still ours.
        if ClipboardRestorePolicy.shouldRestore(
            previous: oldContents,
            ourChangeCount: ourChangeCount,
            currentChangeCount: pasteboard.changeCount
        ), let old = oldContents {
            pasteboard.writeString(old)
        }

        if shouldPressReturnAfterInsert {
            sleep(50_000) // Allow pasteboard restore and target app input state to settle
            pressReturn()
        }
    }

    /// Post a tagged Cmd+V keyDown/keyUp pair.
    static func postCommandV() {
        let source = makeTaggedSource()

        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        keyDown?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)

        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        keyUp?.flags = .maskCommand
        keyUp?.post(tap: .cghidEventTap)
    }

    /// Delete `times` characters at the cursor using the backward-delete key (kVK_Delete = 51, the
    /// "Delete/Backspace" key that removes the character BEFORE the cursor — NOT kVK_ForwardDelete).
    /// Each iteration posts a keyDown + keyUp. Goes through `.cghidEventTap` like `typeToken`; callers
    /// MUST serialize this through the insertion queue. Used by the hybrid provisional controller.
    /// NOTE: like CGEvent Unicode injection, backspace via CGEvent is unreliable in Electron apps —
    /// Round 3 swaps in a commit-only sink for those targets.
    static func pressDelete(times: Int) {
        guard times > 0 else { return }
        let source = makeTaggedSource()
        for _ in 0..<times {
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: true)
            keyDown?.post(tap: .cghidEventTap)
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: false)
            keyUp?.post(tap: .cghidEventTap)
        }
    }

    static func pressReturn() {
        let source = makeTaggedSource()
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: true)
        keyDown?.post(tap: .cghidEventTap)

        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Return), keyDown: false)
        keyUp?.post(tap: .cghidEventTap)
    }
}

// MARK: - P3: clipboard access + conditional restore (design_tech §1.5)

/// Minimal clipboard surface used by `TextInserter.insertText` (tests inject an in-memory fake).
protocol PasteboardAccess: AnyObject {
    var changeCount: Int { get }
    func readString() -> String?
    /// Replace the contents with `string`; returns the change count after the write.
    @discardableResult func writeString(_ string: String) -> Int
}

final class SystemPasteboard: PasteboardAccess {
    static let shared = SystemPasteboard()
    private init() {}

    var changeCount: Int { NSPasteboard.general.changeCount }

    func readString() -> String? { NSPasteboard.general.string(forType: .string) }

    @discardableResult
    func writeString(_ string: String) -> Int {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
        return pasteboard.changeCount
    }
}

enum ClipboardRestorePolicy {
    /// Restore the previous clipboard only if there was one and nothing has written to the clipboard
    /// since our own write (`changeCount` unchanged).
    static func shouldRestore(previous: String?, ourChangeCount: Int, currentChangeCount: Int) -> Bool {
        previous != nil && currentChangeCount == ourChangeCount
    }

    /// Short form used by the design docs: is the clipboard still ours?
    static func shouldRestore(ours: Int, current: Int) -> Bool { ours == current }
}
