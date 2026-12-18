import AppKit

/// Editor window for the local ASR hotword library (macOS). Modeled on
/// `PromptEditorWindow` for visual consistency, but with NO placeholder
/// validation — any free text is valid, so the Save button is always enabled.
final class HotwordEditorWindow: NSObject, NSTextViewDelegate, NSWindowDelegate {
    static let shared = HotwordEditorWindow()

    /// Invoked (on the main thread) whenever the hotword enabled-state is
    /// persisted — via the toggle or on save — so the menu bar can rebuild its
    /// stale checkmark. Set by the AppDelegate at the `editHotwords()` entry.
    var onSaved: (() -> Void)?

    private enum DraftState {
        case blank
        case defaultSeed
        case custom
    }

    private var window: NSWindow!
    private var textView: NSTextView!
    private var placeholderLabel: NSTextField!
    private var enabledCheckbox: NSButton!
    private var statusLabel: NSTextField!
    private var footerLabel: NSTextField!
    private var saveButton: NSButton!
    private var loadedRawText: String = ""
    private var isClosingAfterSave = false

    private override init() {
        super.init()
        setupWindow()
    }

    private func setupWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "ASR 热词库"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let contentView = NSView(frame: window.contentView!.bounds)
        contentView.autoresizingMask = [.width, .height]

        let titleLabel = NSTextField(labelWithString: "编辑本地 ASR 热词库")
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(titleLabel)

        let subtitleLabel = NSTextField(wrappingLabelWithString: "每行一个词条，中英皆可。只放词条 / 专名 / 术语，不要写「把 X 改成 Y」这类指令。")
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(subtitleLabel)

        enabledCheckbox = NSButton(checkboxWithTitle: "启用热词偏置", target: self, action: #selector(toggleEnabled))
        enabledCheckbox.translatesAutoresizingMaskIntoConstraints = false
        enabledCheckbox.setAccessibilityLabel("启用 ASR 热词偏置")
        contentView.addSubview(enabledCheckbox)

        let enabledHintLabel = NSTextField(wrappingLabelWithString: "录音中切换在下一次听写会话生效；取消勾选时请求体与关闭前逐字节一致。")
        enabledHintLabel.font = .systemFont(ofSize: 11)
        enabledHintLabel.textColor = .tertiaryLabelColor
        enabledHintLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(enabledHintLabel)

        let caveatLabel = NSTextField(wrappingLabelWithString: "词条越多偏置越强；过长的词表可能把生僻外文人名误贴成读音相近的列表词。建议精简，高 weight 的词尤其克制。")
        caveatLabel.font = .systemFont(ofSize: 11)
        caveatLabel.textColor = .tertiaryLabelColor
        caveatLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(caveatLabel)

        let toolbarContainer = NSView()
        toolbarContainer.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(toolbarContainer)

        statusLabel = NSTextField(labelWithString: "0 个词条 · 0 字")
        statusLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.maximumNumberOfLines = 1
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toolbarContainer.addSubview(statusLabel)

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        contentView.addSubview(scrollView)

        textView = NSTextView()
        textView.delegate = self
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("ASR 热词库编辑区")
        scrollView.documentView = textView

        // TODO(round3/family): placeholder pinned to clipView (scrollView.contentView)
        // coordinate space, not the textView document — after scroll-then-clear the clip
        // view bounds.origin may be non-zero, offsetting the placeholder. Fix family-wide
        // (PromptEditorWindow shares this), not just this window. Low priority, hard to trigger.
        placeholderLabel = NSTextField(wrappingLabelWithString: "每行输入一个热词，例如：\nQwen3-ASR\n说话人识别\nClaude Code")
        placeholderLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        placeholderLabel.textColor = .placeholderTextColor
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        scrollView.contentView.addSubview(placeholderLabel)

        footerLabel = NSTextField(wrappingLabelWithString: "")
        footerLabel.font = .systemFont(ofSize: 12)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(footerLabel)

        let resetButton = NSButton(title: "恢复默认种子词表", target: self, action: #selector(resetToSeed))
        resetButton.bezelStyle = .rounded
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        resetButton.setAccessibilityLabel("恢复默认种子词表")
        contentView.addSubview(resetButton)

        saveButton = NSButton(title: "保存", target: self, action: #selector(saveAndClose))
        saveButton.bezelStyle = .rounded
        saveButton.translatesAutoresizingMaskIntoConstraints = false
        saveButton.keyEquivalent = "\r"
        saveButton.setAccessibilityLabel("保存热词库")
        contentView.addSubview(saveButton)

        let padding: CGFloat = 16

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: padding),
            titleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            titleLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),

            enabledCheckbox.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 10),
            enabledCheckbox.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            enabledCheckbox.trailingAnchor.constraint(lessThanOrEqualTo: titleLabel.trailingAnchor),

            enabledHintLabel.topAnchor.constraint(equalTo: enabledCheckbox.bottomAnchor, constant: 4),
            enabledHintLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            enabledHintLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),

            caveatLabel.topAnchor.constraint(equalTo: enabledHintLabel.bottomAnchor, constant: 8),
            caveatLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            caveatLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),

            toolbarContainer.topAnchor.constraint(equalTo: caveatLabel.bottomAnchor, constant: 10),
            toolbarContainer.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            toolbarContainer.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            toolbarContainer.heightAnchor.constraint(equalToConstant: 22),

            statusLabel.centerYAnchor.constraint(equalTo: toolbarContainer.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: toolbarContainer.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: toolbarContainer.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerLabel.topAnchor, constant: -10),

            placeholderLabel.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor, constant: 12),
            placeholderLabel.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor, constant: 14),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.contentView.trailingAnchor, constant: -14),

            footerLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            footerLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            footerLabel.bottomAnchor.constraint(equalTo: resetButton.topAnchor, constant: -10),

            resetButton.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            resetButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -padding),

            saveButton.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            saveButton.centerYAnchor.constraint(equalTo: resetButton.centerYAnchor),
        ])

        window.contentView = contentView
    }

    func show() {
        ensureEditMenu()

        let current = HotwordStore.rawText()
        textView.string = current
        loadedRawText = current
        isClosingAfterSave = false
        enabledCheckbox.state = HotwordStore.isEnabled() ? .on : .off

        updateUI()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func textDidChange(_ notification: Notification) {
        updateUI()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isClosingAfterSave {
            return true
        }
        guard hasUnsavedChanges else {
            return true
        }
        let alert = NSAlert()
        alert.messageText = "放弃未保存的修改？"
        alert.informativeText = "关闭窗口后，当前热词草稿不会保存。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "继续编辑")
        alert.addButton(withTitle: "放弃修改")
        let response = alert.runModal()
        return response == .alertSecondButtonReturn
    }

    private var hasUnsavedChanges: Bool {
        textView.string != loadedRawText
    }

    private func updateUI() {
        let currentText = textView.string
        placeholderLabel.isHidden = !currentText.isEmpty

        let entryCount = HotwordStore.flatten(currentText)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .count
        let charCount = currentText.count
        statusLabel.stringValue = "\(entryCount) 个词条 · \(charCount) 字"
        if charCount > HotwordStore.maxLength {
            statusLabel.textColor = .systemOrange
            statusLabel.stringValue = "\(entryCount) 个词条 · \(charCount) 字（过长，注入时将截断到 \(HotwordStore.maxLength) 字）"
        } else {
            statusLabel.textColor = .secondaryLabelColor
        }

        footerLabel.stringValue = footerText(for: draftState(for: currentText))
    }

    private func draftState(for text: String) -> DraftState {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .blank
        }
        if trimmed == HotwordSeed.defaultText.trimmingCharacters(in: .whitespacesAndNewlines) {
            return .defaultSeed
        }
        return .custom
    }

    private func footerText(for state: DraftState) -> String {
        switch state {
        case .blank:
            return "当前为空；保存后听写将不带任何热词（等同关闭热词偏置）"
        case .defaultSeed:
            return "当前为内置默认种子词表"
        case .custom:
            return "自定义热词，保存后对新的听写会话生效"
        }
    }

    private func ensureEditMenu() {
        if NSApp.mainMenu == nil {
            NSApp.mainMenu = NSMenu()
        }
        let mainMenu = NSApp.mainMenu!
        if mainMenu.item(withTitle: "Edit") == nil {
            let editMenu = NSMenu(title: "Edit")
            editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
            editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
            let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
            editMenuItem.submenu = editMenu
            mainMenu.addItem(editMenuItem)
        }
    }

    @objc private func toggleEnabled() {
        HotwordStore.setEnabled(enabledCheckbox.state == .on)
        onSaved?()
    }

    @objc private func resetToSeed() {
        let alert = NSAlert()
        alert.messageText = "恢复为内置种子词表？"
        alert.informativeText = "当前编辑区内容会被默认种子词表覆盖。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "恢复")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        textView.string = HotwordSeed.defaultText
        updateUI()
    }

    @objc private func saveAndClose() {
        HotwordStore.saveRawText(textView.string)
        HotwordStore.setEnabled(enabledCheckbox.state == .on)
        loadedRawText = textView.string
        isClosingAfterSave = true
        onSaved?()
        window.close()
    }
}
