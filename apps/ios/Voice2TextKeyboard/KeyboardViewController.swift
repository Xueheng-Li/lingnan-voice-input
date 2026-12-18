import UIKit
import SwiftUI

class KeyboardViewController: UIInputViewController {
    private var hostingController: UIHostingController<KeyboardView>?

    override func viewDidLoad() {
        super.viewDidLoad()

        let keyboardView = KeyboardView(
            proxy: textDocumentProxy,
            advanceToNextInputMode: { [weak self] in
                self?.advanceToNextInputMode()
            },
            dismissKeyboard: { [weak self] in
                self?.dismissKeyboard()
            }
        )

        let hosting = UIHostingController(rootView: keyboardView)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        hosting.view.backgroundColor = .clear

        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)

        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        hostingController = hosting

        // Set keyboard height
        let heightConstraint = view.heightAnchor.constraint(equalToConstant: 260)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true

        // Observe Darwin notification for transcription ready
        DarwinNotificationCenter.observe(DarwinNotificationCenter.transcriptionReady) { [weak self] in
            DispatchQueue.main.async {
                self?.handleTranscriptionReady()
            }
        }

        // Observe streaming token notifications — forward to in-process NotificationCenter for KeyboardView
        DarwinNotificationCenter.observe(DarwinNotificationCenter.streamingToken) {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .keyboardStreamingToken, object: nil)
            }
        }

        DarwinNotificationCenter.observe(DarwinNotificationCenter.streamingComplete) {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .keyboardStreamingComplete, object: nil)
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // When keyboard reappears (e.g., after switching keyboards and back), reset any
        // stale processing state so the mic button is usable again.
        NotificationCenter.default.post(name: .keyboardResetIfStale, object: nil)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        DarwinNotificationCenter.removeObserver(DarwinNotificationCenter.transcriptionReady)
        DarwinNotificationCenter.removeObserver(DarwinNotificationCenter.streamingToken)
        DarwinNotificationCenter.removeObserver(DarwinNotificationCenter.streamingComplete)
    }

    private func handleTranscriptionReady() {
        let shared = SharedDefaults.shared
        if shared.transcriptionReady, !shared.lastTranscription.isEmpty {
            // The KeyboardView will read from SharedDefaults via its polling timer
            // No need to auto-insert here; user taps "send" button
        }
    }
}

extension Notification.Name {
    static let keyboardStreamingToken   = Notification.Name("keyboardStreamingToken")
    static let keyboardStreamingComplete = Notification.Name("keyboardStreamingComplete")
    static let keyboardResetIfStale     = Notification.Name("keyboardResetIfStale")
}
