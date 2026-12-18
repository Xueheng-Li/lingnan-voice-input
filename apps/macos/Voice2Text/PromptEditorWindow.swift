import AppKit

final class PromptEditorWindow: NSObject, NSTextViewDelegate, NSWindowDelegate {
    static let shared = PromptEditorWindow()

    private enum DraftTemplateState {
        case blank
        case defaultTemplate
        case custom
    }

    private var window: NSWindow!
    private var textView: NSTextView!
    private var placeholderLabel: NSTextField!
    private var warningLabel: NSTextField!
    private var errorLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var footerLabel: NSTextField!
    private var saveButton: NSButton!
    private var loadedTemplateText: String = LLMService.defaultRefineTemplate
    private var isClosingAfterSave = false

    private override init() {
        super.init()
        setupWindow()
    }

    private func setupWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "AI 润色模板"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let contentView = NSView(frame: window.contentView!.bounds)
        contentView.autoresizingMask = [.width, .height]

        let titleLabel = NSTextField(labelWithString: "编辑发送给模型的完整模板")
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(titleLabel)

        let subtitleLabel = NSTextField(labelWithString: "必须包含 {{TRANSCRIPT}}，运行时会替换为本次转写文本")
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(subtitleLabel)

        warningLabel = NSTextField(wrappingLabelWithString: "")
        warningLabel.font = .systemFont(ofSize: 12)
        warningLabel.textColor = .systemOrange
        warningLabel.isHidden = true
        warningLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(warningLabel)

        let toolbarContainer = NSView()
        toolbarContainer.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(toolbarContainer)

        statusLabel = NSTextField(labelWithString: "默认模板")
        statusLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        toolbarContainer.addSubview(statusLabel)

        let insertButton = NSButton(title: "插入 {{TRANSCRIPT}}", target: self, action: #selector(insertPlaceholder))
        insertButton.bezelStyle = .rounded
        insertButton.translatesAutoresizingMaskIntoConstraints = false
        insertButton.setAccessibilityLabel("插入转写文本占位符")
        toolbarContainer.addSubview(insertButton)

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
        textView.setAccessibilityLabel("AI 润色模板编辑区")
        scrollView.documentView = textView

        placeholderLabel = NSTextField(wrappingLabelWithString: "请输入完整润色模板，且必须包含 {{TRANSCRIPT}}")
        placeholderLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        placeholderLabel.textColor = .placeholderTextColor
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        scrollView.contentView.addSubview(placeholderLabel)

        errorLabel = NSTextField(wrappingLabelWithString: "")
        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = .systemRed
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(errorLabel)

        footerLabel = NSTextField(labelWithString: "当前展示的是默认模板内容；保存后会回到默认模板")
        footerLabel.font = .systemFont(ofSize: 12)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(footerLabel)

        let resetButton = NSButton(title: "恢复默认模板", target: self, action: #selector(resetToDefault))
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        resetButton.setAccessibilityLabel("恢复默认模板")
        contentView.addSubview(resetButton)

        saveButton = NSButton(title: "保存", target: self, action: #selector(saveAndClose))
        saveButton.translatesAutoresizingMaskIntoConstraints = false
        saveButton.keyEquivalent = "\r"
        saveButton.setAccessibilityLabel("保存模板")
        contentView.addSubview(saveButton)

        let padding: CGFloat = 16

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: padding),
            titleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            titleLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),

            warningLabel.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 8),
            warningLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            warningLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),

            toolbarContainer.topAnchor.constraint(equalTo: warningLabel.bottomAnchor, constant: 10),
            toolbarContainer.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            toolbarContainer.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            toolbarContainer.heightAnchor.constraint(equalToConstant: 30),

            statusLabel.centerYAnchor.constraint(equalTo: toolbarContainer.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor),

            insertButton.trailingAnchor.constraint(equalTo: toolbarContainer.trailingAnchor),
            insertButton.centerYAnchor.constraint(equalTo: toolbarContainer.centerYAnchor),

            scrollView.topAnchor.constraint(equalTo: toolbarContainer.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -10),

            placeholderLabel.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor, constant: 12),
            placeholderLabel.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor, constant: 14),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: scrollView.contentView.trailingAnchor, constant: -14),

            errorLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            errorLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            errorLabel.bottomAnchor.constraint(equalTo: footerLabel.topAnchor, constant: -10),

            footerLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            footerLabel.trailingAnchor.constraint(lessThanOrEqualTo: titleLabel.trailingAnchor),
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

        let current = RefineTemplateConfig.draftTemplate()
        let initialTemplate = current ?? LLMService.defaultRefineTemplate
        textView.string = initialTemplate
        loadedTemplateText = initialTemplate
        isClosingAfterSave = false
        warningLabel.stringValue = ""
        warningLabel.isHidden = true
        if let current, LLMService.validateRefineTemplate(current) != .valid {
            warningLabel.stringValue = "你当前的旧配置缺少 {{TRANSCRIPT}}，请补充后再保存"
            warningLabel.isHidden = false
        }

        updateValidationUI()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func textDidChange(_ notification: Notification) {
        updateValidationUI()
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
        alert.informativeText = "关闭窗口后，当前模板草稿不会保存。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "继续编辑")
        alert.addButton(withTitle: "放弃修改")
        let response = alert.runModal()
        return response == .alertSecondButtonReturn
    }

    private func updateValidationUI() {
        let currentText = textView.string
        let validation = LLMService.validateRefineTemplate(currentText)
        placeholderLabel.isHidden = !currentText.isEmpty

        let draftState = draftState(for: currentText)
        statusLabel.stringValue = statusText(for: draftState)
        footerLabel.stringValue = descriptionText(for: draftState)

        switch validation {
        case .valid, .empty:
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
            saveButton.isEnabled = true
        case .missingPlaceholder, .invalidPlaceholderFormat, .tooLong:
            errorLabel.stringValue = validation.errorMessage ?? ""
            errorLabel.isHidden = false
            saveButton.isEnabled = false
        }
    }

    private var hasUnsavedChanges: Bool {
        textView.string != loadedTemplateText
    }

    private func draftState(for text: String) -> DraftTemplateState {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .blank
        }
        if trimmed == LLMService.defaultRefineTemplate {
            return .defaultTemplate
        }
        return .custom
    }

    private func statusText(for state: DraftTemplateState) -> String {
        switch state {
        case .blank:
            return "空白草稿"
        case .defaultTemplate:
            return "默认模板"
        case .custom:
            return "自定义模板"
        }
    }

    private func descriptionText(for state: DraftTemplateState) -> String {
        switch state {
        case .blank:
            return "当前展示的是空白草稿；如果现在保存，会回退到默认模板"
        case .defaultTemplate:
            return "当前展示的是默认模板内容；保存后会回到默认模板"
        case .custom:
            return "当前展示的是自定义模板草稿，保存后会覆盖当前生效模板"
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

    @objc private func insertPlaceholder() {
        textView.insertText(RefineTemplateConfig.placeholder, replacementRange: textView.selectedRange())
        updateValidationUI()
    }

    @objc private func resetToDefault() {
        textView.string = LLMService.defaultRefineTemplate
        warningLabel.isHidden = true
        updateValidationUI()
    }

    @objc private func saveAndClose() {
        let trimmed = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let validation = LLMService.validateRefineTemplate(trimmed)

        switch validation {
        case .empty:
            RefineTemplateConfig.saveCustomTemplate(nil)
        case .valid:
            if trimmed == LLMService.defaultRefineTemplate {
                RefineTemplateConfig.saveCustomTemplate(nil)
            } else {
                RefineTemplateConfig.saveCustomTemplate(trimmed)
            }
        case .missingPlaceholder, .invalidPlaceholderFormat, .tooLong:
            NSSound.beep()
            errorLabel.stringValue = validation.errorMessage ?? ""
            errorLabel.isHidden = false
            saveButton.isEnabled = false
            return
        }

        loadedTemplateText = trimmed.isEmpty ? LLMService.defaultRefineTemplate : trimmed
        isClosingAfterSave = true
        window.close()
    }
}
