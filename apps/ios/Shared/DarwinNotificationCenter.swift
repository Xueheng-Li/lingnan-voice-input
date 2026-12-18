import Foundation

/// Lightweight wrapper around CFNotificationCenterGetDarwinNotifyCenter for cross-process
/// IPC between the main app and the keyboard extension.
///
/// Darwin notifications are system-wide and carry no payload; use SharedDefaults to
/// exchange actual data before posting a notification.
enum DarwinNotificationCenter {

    // MARK: - Notification Names

    /// Main app posts this after a transcription result is written to SharedDefaults.
    static let transcriptionReady = "com.example.lingnanvoice.transcriptionReady"

    /// Keyboard extension posts this to request that the main app starts recording.
    static let recordingRequested = "com.example.lingnanvoice.recordingRequested"

    /// Main app posts this when recording has stopped (either by completion or cancellation).
    static let recordingStopped   = "com.example.lingnanvoice.recordingStopped"

    /// Main app posts this for each streaming token batch during AI polish (for keyboard live typing effect).
    static let streamingToken     = "com.example.lingnanvoice.streamingToken"

    /// Main app posts this when AI streaming polish is complete.
    static let streamingComplete  = "com.example.lingnanvoice.streamingComplete"

    /// Main app or keyboard extension posts this when shared settings change.
    static let sharedSettingsChanged = "com.example.lingnanvoice.sharedSettingsChanged"

    /// Main app posts this when LLM configuration changes.
    static let llmConfigurationChanged = "com.example.lingnanvoice.llmConfigurationChanged"

    // MARK: - Callback Storage

    /// Stored callbacks keyed by notification name. Must be retained to prevent deallocation.
    private static var observers: [String: () -> Void] = [:]

    // MARK: - Post

    /// Post a Darwin notification visible to all processes.
    static func post(_ name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }

    // MARK: - Observe

    /// Start observing a Darwin notification. Only one callback per name is supported;
    /// calling this again with the same name replaces the previous observer.
    static func observe(_ name: String, callback: @escaping () -> Void) {
        // Remove any existing observer for this name first
        removeObserver(name)

        observers[name] = callback

        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center,
            Unmanaged.passUnretained(self as AnyObject).toOpaque(),
            { _, _, cfName, _, _ in
                guard let cfName = cfName else { return }
                let name = cfName.rawValue as String
                DarwinNotificationCenter.observers[name]?()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
    }

    // MARK: - Remove

    /// Stop observing a Darwin notification and release the stored callback.
    static func removeObserver(_ name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveObserver(
            center,
            Unmanaged.passUnretained(self as AnyObject).toOpaque(),
            CFNotificationName(name as CFString),
            nil
        )
        observers.removeValue(forKey: name)
    }
}
