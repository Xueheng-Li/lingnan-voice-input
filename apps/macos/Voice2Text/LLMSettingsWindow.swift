import AppKit

class LLMSettingsWindow {
    static let shared = LLMSettingsWindow()

    private static let providerKey = "llmProvider"
    private static let baseURLKey = "llmBaseURL"
    private static let modelKey = "llmModel"
    private static let apiKeyKey = "llmApiKey"

    private var window: NSWindow!
    private var providerPopup: NSPopUpButton!
    private var baseURLField: NSTextField!
    private var modelField: NSTextField!
    private var apiKeyField: NSTextField!
    private var hintLabel: NSTextField!
    private var testButton: NSButton!
    private var testSpinner: NSProgressIndicator!
    private var testResultLabel: NSTextField!
    private var testTask: Task<Void, Never>?

    var onSaved: (() -> Void)?

    private init() {
        setupWindow()
    }

    private func setupWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 380),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "LLM 设置"
        window.isReleasedWhenClosed = false

        let contentView = NSView(frame: window.contentView!.bounds)
        contentView.autoresizingMask = [.width, .height]

        let padding: CGFloat = 20
        let labelWidth: CGFloat = 120

        // --- Field rows ---
        func makeRow(labelText: String, placeholder: String) -> (NSView, NSTextField) {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false

            let label = NSTextField(labelWithString: labelText)
            label.font = .systemFont(ofSize: 13)
            label.alignment = .right
            label.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(label)

            let field = NSTextField()
            field.font = .systemFont(ofSize: 13)
            field.placeholderString = placeholder
            field.bezelStyle = .roundedBezel
            field.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(field)

            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                label.widthAnchor.constraint(equalToConstant: labelWidth),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),

                field.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
                field.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                field.centerYAnchor.constraint(equalTo: row.centerYAnchor),

                row.heightAnchor.constraint(equalToConstant: 28),
            ])

            return (row, field)
        }

        let providerRow = NSView()
        providerRow.translatesAutoresizingMaskIntoConstraints = false

        let providerLabel = NSTextField(labelWithString: "供应商")
        providerLabel.font = .systemFont(ofSize: 13)
        providerLabel.alignment = .right
        providerLabel.translatesAutoresizingMaskIntoConstraints = false
        providerRow.addSubview(providerLabel)

        let providerPopup = NSPopUpButton()
        providerPopup.font = .systemFont(ofSize: 13)
        providerPopup.translatesAutoresizingMaskIntoConstraints = false
        providerPopup.target = self
        providerPopup.action = #selector(providerChanged)
        providerRow.addSubview(providerPopup)
        self.providerPopup = providerPopup

        for provider in LLMProvider.allCases {
            providerPopup.addItem(withTitle: provider.displayName)
            providerPopup.lastItem?.representedObject = provider.rawValue
        }

        NSLayoutConstraint.activate([
            providerLabel.leadingAnchor.constraint(equalTo: providerRow.leadingAnchor),
            providerLabel.widthAnchor.constraint(equalToConstant: labelWidth),
            providerLabel.centerYAnchor.constraint(equalTo: providerRow.centerYAnchor),

            providerPopup.leadingAnchor.constraint(equalTo: providerLabel.trailingAnchor, constant: 8),
            providerPopup.trailingAnchor.constraint(equalTo: providerRow.trailingAnchor),
            providerPopup.centerYAnchor.constraint(equalTo: providerRow.centerYAnchor),

            providerRow.heightAnchor.constraint(equalToConstant: 28),
        ])

        let (row1, f1) = makeRow(labelText: "API 地址", placeholder: "")
        let (row2, f2) = makeRow(labelText: "模型", placeholder: "google/gemini-3-flash-preview")
        let (row3, f3) = makeRow(labelText: "API Key", placeholder: "sk-...")

        baseURLField = f1
        modelField = f2
        apiKeyField = f3

        // Stack view for rows
        let stackView = NSStackView(views: [providerRow, row1, row2, row3])
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 14
        stackView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stackView)

        // Hint label
        let hint = NSTextField(labelWithString: "")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(hint)
        hintLabel = hint

        // Test connection row
        let testBtn = NSButton(title: "检测链接", target: self, action: #selector(testConnection))
        testBtn.bezelStyle = .rounded
        testBtn.font = .systemFont(ofSize: 13)
        testBtn.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(testBtn)
        testButton = testBtn

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(spinner)
        testSpinner = spinner

        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(statusLabel)
        testResultLabel = statusLabel

        // Bottom bar
        let resetButton = NSButton(title: "重置为文件配置", target: self, action: #selector(resetToFileConfig))
        resetButton.translatesAutoresizingMaskIntoConstraints = false

        let saveButton = NSButton(title: "保存", target: self, action: #selector(saveAndClose))
        saveButton.translatesAutoresizingMaskIntoConstraints = false
        saveButton.keyEquivalent = "\r"

        contentView.addSubview(resetButton)
        contentView.addSubview(saveButton)

        // Layout
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: padding),
            stackView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            stackView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            hint.topAnchor.constraint(equalTo: stackView.bottomAnchor, constant: 12),
            hint.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding + labelWidth + 8),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -padding),

            testBtn.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 14),
            testBtn.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding + labelWidth + 8),

            spinner.leadingAnchor.constraint(equalTo: testBtn.trailingAnchor, constant: 8),
            spinner.centerYAnchor.constraint(equalTo: testBtn.centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 16),
            spinner.heightAnchor.constraint(equalToConstant: 16),

            statusLabel.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 6),
            statusLabel.centerYAnchor.constraint(equalTo: testBtn.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -padding),

            resetButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            resetButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -padding),

            saveButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),
            saveButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -padding),
        ])

        window.contentView = contentView

        // Cancel test task when window closes via X button
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.testTask?.cancel()
        }
    }

    func show() {
        ensureEditMenu()
        let defaults = UserDefaults.standard
        let provider = defaults.string(forKey: Self.providerKey)
            .flatMap(LLMProvider.init(storageValue:))
            ?? LLMService.shared.configuredProvider
        selectProvider(provider)
        baseURLField.stringValue = defaults.string(forKey: Self.baseURLKey) ?? ""
        modelField.stringValue = defaults.string(forKey: Self.modelKey) ?? ""
        apiKeyField.stringValue = defaults.string(forKey: Self.apiKeyKey) ?? ""
        refreshProviderUI()

        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc private func resetToFileConfig() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.providerKey)
        defaults.removeObject(forKey: Self.baseURLKey)
        defaults.removeObject(forKey: Self.modelKey)
        defaults.removeObject(forKey: Self.apiKeyKey)

        baseURLField.stringValue = ""
        modelField.stringValue = ""
        apiKeyField.stringValue = ""

        LLMService.shared.reloadFromEnv()
        selectProvider(LLMService.shared.configuredProvider)
        refreshProviderUI()
        onSaved?()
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

    @objc private func providerChanged() {
        refreshProviderUI()
        clearTestResult()
    }

    @objc private func saveAndClose() {
        testTask?.cancel()
        let defaults = UserDefaults.standard

        let provider = selectedProvider()
        let baseURL = baseURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKey = apiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        defaults.set(provider.rawValue, forKey: Self.providerKey)

        if baseURL.isEmpty {
            defaults.removeObject(forKey: Self.baseURLKey)
        } else {
            defaults.set(baseURL, forKey: Self.baseURLKey)
        }

        if model.isEmpty {
            defaults.removeObject(forKey: Self.modelKey)
        } else {
            defaults.set(model, forKey: Self.modelKey)
        }

        if apiKey.isEmpty {
            defaults.removeObject(forKey: Self.apiKeyKey)
        } else {
            defaults.set(apiKey, forKey: Self.apiKeyKey)
        }

        LLMService.shared.configure(
            provider: provider,
            baseURL: baseURL.isEmpty ? nil : baseURL,
            model: model.isEmpty ? nil : model,
            apiKey: apiKey.isEmpty ? nil : apiKey
        )

        onSaved?()
        window.close()
    }

    private func selectedProvider() -> LLMProvider {
        guard let rawValue = providerPopup.selectedItem?.representedObject as? String,
              let provider = LLMProvider(storageValue: rawValue) else {
            return .openAICompatible
        }
        return provider
    }

    private func selectProvider(_ provider: LLMProvider) {
        guard let item = providerPopup.itemArray.first(where: {
            ($0.representedObject as? String) == provider.rawValue
        }) else { return }
        providerPopup.select(item)
    }

    private func refreshProviderUI() {
        switch selectedProvider() {
        case .openAICompatible:
            baseURLField.placeholderString = "https://openrouter.ai/api"
            hintLabel.stringValue = "OpenAI Compatible: 可填写域名、/api、/v1 或完整 chat/completions 地址。留空字段将使用 env 文件配置。"
        case .ollamaNative:
            baseURLField.placeholderString = "http://127.0.0.1:11434"
            hintLabel.stringValue = "Ollama Native: 填服务根地址即可，程序会自动调用 /api/chat 并关闭 thinking。API Key 可留空。"
        }
    }

    // MARK: - Test Connection

    @objc private func testConnection() {
        testTask?.cancel()

        let provider = selectedProvider()
        let baseURL = baseURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKey = apiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !baseURL.isEmpty else {
            showTestResult(success: false, message: "请填写 API 地址")
            return
        }
        guard !model.isEmpty else {
            showTestResult(success: false, message: "请填写模型名称")
            return
        }

        // Show testing state
        testButton.isEnabled = false
        testSpinner.isHidden = false
        testSpinner.startAnimation(nil)
        testResultLabel.textColor = .secondaryLabelColor
        testResultLabel.stringValue = "正在检测..."
        testResultLabel.isHidden = false

        testTask = Task {
            do {
                let result = try await LLMService.testConnection(
                    provider: provider, baseURL: baseURL, model: model, apiKey: apiKey
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    showTestResult(success: true, message: "连接成功 (模型: \(result.modelName), 延迟: \(result.latencyMs)ms)")
                }
            } catch {
                guard !Task.isCancelled else { return }
                let msg = Self.friendlyErrorMessage(error)
                await MainActor.run {
                    showTestResult(success: false, message: msg)
                }
            }
        }
    }

    private func showTestResult(success: Bool, message: String) {
        testButton.isEnabled = true
        testSpinner.stopAnimation(nil)
        testSpinner.isHidden = true
        testResultLabel.textColor = success ? .systemGreen : .systemRed
        testResultLabel.stringValue = (success ? "✓ " : "✗ ") + message
        testResultLabel.isHidden = false
    }

    private func clearTestResult() {
        testTask?.cancel()
        testResultLabel.stringValue = ""
        testResultLabel.isHidden = true
        testSpinner.stopAnimation(nil)
        testSpinner.isHidden = true
        testButton.isEnabled = true
    }

    private static func friendlyErrorMessage(_ error: Error) -> String {
        if let llmError = error as? LLMError {
            switch llmError {
            case .invalidURL(let url):
                return "无效的 URL: \(url)"
            case .httpError(let code, let body):
                if code == 401 || code == 403 {
                    return "认证失败 (HTTP \(code))，请检查 API Key"
                }
                if code == 404 {
                    return "接口不存在 (HTTP 404)，请检查 API 地址"
                }
                if code == 429 {
                    return "请求频率限制 (HTTP 429)，请稍后重试"
                }
                return "HTTP \(code): \(String(body.prefix(80)))"
            case .invalidResponse:
                return "无效的服务器响应"
            default:
                return llmError.localizedDescription
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorTimedOut:
                return "连接超时 (10s)，请检查网络或 API 地址"
            case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost:
                return "无法连接到服务器，请检查 API 地址"
            case NSURLErrorNotConnectedToInternet:
                return "无网络连接"
            case NSURLErrorSecureConnectionFailed:
                return "SSL/TLS 连接失败"
            default:
                return "网络错误: \(nsError.localizedDescription)"
            }
        }
        return "检测失败: \(error.localizedDescription)"
    }
}
