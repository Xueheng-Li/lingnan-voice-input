import AppKit

final class ASRSettingsWindow: NSObject, NSTextFieldDelegate {
    static let shared = ASRSettingsWindow()

    private enum Preset: String, CaseIterable {
        case local = "本地 MLX（默认）"
        case remote = "远端 HTTPS 示例"
        case lan = "局域网服务示例"
        case custom = "自定义"

        var baseURLString: String? {
            switch self {
            case .local:
                return ASRService.defaultBaseURL.absoluteString
            case .remote:
                return "https://asr.example.com"
            case .lan:
                return "http://192.0.2.10:8990"
            case .custom:
                return nil
            }
        }
    }

    private var window: NSWindow!
    private var presetPopup: NSPopUpButton!
    private var baseURLField: NSTextField!
    private var helperLabel: NSTextField!
    private var transcriptionPreviewLabel: NSTextField!
    private var healthPreviewLabel: NSTextField!
    private var statusLabel: NSTextField!

    // 说话人识别服务（diarization）—— 与 ASR 端点同套校验，默认 loopback。
    private var diarizationField: NSTextField!
    private var diarizationAutoToggle: NSButton!

    // 访问令牌（Bearer）—— ASR + 说话人识别共用；留空使用内置默认令牌。
    private var apiTokenField: NSSecureTextField!

    /// Auto-identify speakers after a recording finishes (mirrors `diarizationAutoIdentify`).
    private static let diarizationAutoIdentifyKey = "diarizationAutoIdentify"

    var onSaved: (() -> Void)?

    private override init() {
        super.init()
        setupWindow()
    }

    func show() {
        ensureEditMenu()
        let rawValue = ASRService.storedBaseURLString()?.trimmingCharacters(in: .whitespacesAndNewlines)
        baseURLField.stringValue = (rawValue?.isEmpty == false) ? rawValue! : ASRService.defaultBaseURL.absoluteString
        syncPresetSelection(for: baseURLField.stringValue)

        let diarRaw = DiarizationService.storedBaseURLString()?.trimmingCharacters(in: .whitespacesAndNewlines)
        diarizationField.stringValue = (diarRaw?.isEmpty == false) ? diarRaw! : DiarizationService.defaultBaseURL.absoluteString
        diarizationAutoToggle.state = UserDefaults.standard.bool(forKey: Self.diarizationAutoIdentifyKey) ? .on : .off

        apiTokenField.stringValue = APIAuth.storedOverride() ?? ""

        updatePreview()

        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        window.makeFirstResponder(baseURLField)
    }

    private func setupWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "服务地址"
        window.isReleasedWhenClosed = false

        let contentView = NSView(frame: window.contentView!.bounds)
        contentView.autoresizingMask = [.width, .height]
        window.contentView = contentView

        let padding: CGFloat = 20
        let labelWidth: CGFloat = 110

        let titleLabel = NSTextField(labelWithString: "设置语音转写服务的基础地址。保存后会立即用于普通转写和会议转写。")
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(titleLabel)

        let presetLabel = NSTextField(labelWithString: "快速选择")
        presetLabel.alignment = .right
        presetLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(presetLabel)

        let presetPopup = NSPopUpButton()
        presetPopup.translatesAutoresizingMaskIntoConstraints = false
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged)
        Preset.allCases.forEach { presetPopup.addItem(withTitle: $0.rawValue) }
        self.presetPopup = presetPopup
        contentView.addSubview(presetPopup)

        let baseURLLabel = NSTextField(labelWithString: "基础地址")
        baseURLLabel.alignment = .right
        baseURLLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(baseURLLabel)

        let baseURLField = NSTextField()
        baseURLField.placeholderString = ASRService.defaultBaseURL.absoluteString
        baseURLField.translatesAutoresizingMaskIntoConstraints = false
        baseURLField.delegate = self
        self.baseURLField = baseURLField
        contentView.addSubview(baseURLField)

        let helperLabel = NSTextField(labelWithString: "只需填写基础地址，程序会自动使用 /v1/audio/transcriptions 和 /v1/models。")
        helperLabel.font = .systemFont(ofSize: 11)
        helperLabel.textColor = .secondaryLabelColor
        helperLabel.translatesAutoresizingMaskIntoConstraints = false
        self.helperLabel = helperLabel
        contentView.addSubview(helperLabel)

        let transcriptionPreview = NSTextField(labelWithString: "")
        transcriptionPreview.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        transcriptionPreview.textColor = .secondaryLabelColor
        transcriptionPreview.translatesAutoresizingMaskIntoConstraints = false
        self.transcriptionPreviewLabel = transcriptionPreview
        contentView.addSubview(transcriptionPreview)

        let healthPreview = NSTextField(labelWithString: "")
        healthPreview.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        healthPreview.textColor = .secondaryLabelColor
        healthPreview.translatesAutoresizingMaskIntoConstraints = false
        self.healthPreviewLabel = healthPreview
        contentView.addSubview(healthPreview)

        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        self.statusLabel = statusLabel
        contentView.addSubview(statusLabel)

        // —— 说话人识别服务（diarization）section ——
        let diarSeparator = NSBox()
        diarSeparator.boxType = .separator
        diarSeparator.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(diarSeparator)

        let diarTitle = NSTextField(labelWithString: "说话人识别服务（用于会议「识别说话人」，本机默认）")
        diarTitle.font = .systemFont(ofSize: 12)
        diarTitle.textColor = .secondaryLabelColor
        diarTitle.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(diarTitle)

        let diarLabel = NSTextField(labelWithString: "识别地址")
        diarLabel.alignment = .right
        diarLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(diarLabel)

        let diarizationField = NSTextField()
        diarizationField.placeholderString = DiarizationService.defaultBaseURL.absoluteString
        diarizationField.translatesAutoresizingMaskIntoConstraints = false
        diarizationField.delegate = self
        self.diarizationField = diarizationField
        contentView.addSubview(diarizationField)

        let diarAutoToggle = NSButton(checkboxWithTitle: "录音结束后自动识别说话人", target: nil, action: nil)
        diarAutoToggle.translatesAutoresizingMaskIntoConstraints = false
        self.diarizationAutoToggle = diarAutoToggle
        contentView.addSubview(diarAutoToggle)

        // —— 访问令牌（Bearer）section ——
        let tokenSeparator = NSBox()
        tokenSeparator.boxType = .separator
        tokenSeparator.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(tokenSeparator)

        let tokenLabel = NSTextField(labelWithString: "访问令牌")
        tokenLabel.alignment = .right
        tokenLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(tokenLabel)

        let apiTokenField = NSSecureTextField()
        apiTokenField.placeholderString = "留空使用内置默认令牌"
        apiTokenField.translatesAutoresizingMaskIntoConstraints = false
        apiTokenField.delegate = self
        self.apiTokenField = apiTokenField
        contentView.addSubview(apiTokenField)

        let tokenHelper = NSTextField(labelWithString: "ASR 与说话人识别服务共用此令牌（Bearer）。留空使用内置默认令牌。")
        tokenHelper.font = .systemFont(ofSize: 11)
        tokenHelper.textColor = .secondaryLabelColor
        tokenHelper.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(tokenHelper)

        let resetButton = NSButton(title: "恢复默认", target: self, action: #selector(resetToDefault))
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(resetButton)

        let saveButton = NSButton(title: "保存", target: self, action: #selector(saveAndClose))
        saveButton.keyEquivalent = "\r"
        saveButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(saveButton)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: padding),
            titleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            titleLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            presetLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 16),
            presetLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            presetLabel.widthAnchor.constraint(equalToConstant: labelWidth),

            presetPopup.centerYAnchor.constraint(equalTo: presetLabel.centerYAnchor),
            presetPopup.leadingAnchor.constraint(equalTo: presetLabel.trailingAnchor, constant: 8),
            presetPopup.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            baseURLLabel.topAnchor.constraint(equalTo: presetLabel.bottomAnchor, constant: 16),
            baseURLLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            baseURLLabel.widthAnchor.constraint(equalToConstant: labelWidth),

            baseURLField.centerYAnchor.constraint(equalTo: baseURLLabel.centerYAnchor),
            baseURLField.leadingAnchor.constraint(equalTo: baseURLLabel.trailingAnchor, constant: 8),
            baseURLField.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            helperLabel.topAnchor.constraint(equalTo: baseURLField.bottomAnchor, constant: 8),
            helperLabel.leadingAnchor.constraint(equalTo: baseURLField.leadingAnchor),
            helperLabel.trailingAnchor.constraint(equalTo: baseURLField.trailingAnchor),

            transcriptionPreview.topAnchor.constraint(equalTo: helperLabel.bottomAnchor, constant: 12),
            transcriptionPreview.leadingAnchor.constraint(equalTo: baseURLField.leadingAnchor),
            transcriptionPreview.trailingAnchor.constraint(equalTo: baseURLField.trailingAnchor),

            healthPreview.topAnchor.constraint(equalTo: transcriptionPreview.bottomAnchor, constant: 6),
            healthPreview.leadingAnchor.constraint(equalTo: baseURLField.leadingAnchor),
            healthPreview.trailingAnchor.constraint(equalTo: baseURLField.trailingAnchor),

            statusLabel.topAnchor.constraint(equalTo: healthPreview.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: baseURLField.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: baseURLField.trailingAnchor),

            diarSeparator.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 16),
            diarSeparator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            diarSeparator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            diarTitle.topAnchor.constraint(equalTo: diarSeparator.bottomAnchor, constant: 12),
            diarTitle.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            diarTitle.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            diarLabel.topAnchor.constraint(equalTo: diarTitle.bottomAnchor, constant: 14),
            diarLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            diarLabel.widthAnchor.constraint(equalToConstant: labelWidth),

            diarizationField.centerYAnchor.constraint(equalTo: diarLabel.centerYAnchor),
            diarizationField.leadingAnchor.constraint(equalTo: diarLabel.trailingAnchor, constant: 8),
            diarizationField.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            diarAutoToggle.topAnchor.constraint(equalTo: diarizationField.bottomAnchor, constant: 10),
            diarAutoToggle.leadingAnchor.constraint(equalTo: diarizationField.leadingAnchor),
            diarAutoToggle.trailingAnchor.constraint(equalTo: diarizationField.trailingAnchor),

            tokenSeparator.topAnchor.constraint(equalTo: diarAutoToggle.bottomAnchor, constant: 16),
            tokenSeparator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            tokenSeparator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            tokenLabel.topAnchor.constraint(equalTo: tokenSeparator.bottomAnchor, constant: 14),
            tokenLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            tokenLabel.widthAnchor.constraint(equalToConstant: labelWidth),

            apiTokenField.centerYAnchor.constraint(equalTo: tokenLabel.centerYAnchor),
            apiTokenField.leadingAnchor.constraint(equalTo: tokenLabel.trailingAnchor, constant: 8),
            apiTokenField.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),

            tokenHelper.topAnchor.constraint(equalTo: apiTokenField.bottomAnchor, constant: 8),
            tokenHelper.leadingAnchor.constraint(equalTo: apiTokenField.leadingAnchor),
            tokenHelper.trailingAnchor.constraint(equalTo: apiTokenField.trailingAnchor),

            resetButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: padding),
            resetButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -padding),

            saveButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -padding),
            saveButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -padding),
        ])
    }

    func controlTextDidChange(_ obj: Notification) {
        syncPresetSelection(for: baseURLField.stringValue)
        updatePreview()
    }

    @objc private func presetChanged() {
        guard let preset = selectedPreset(), let baseURLString = preset.baseURLString else {
            return
        }
        baseURLField.stringValue = baseURLString
        updatePreview()
    }

    @objc private func resetToDefault() {
        UserDefaults.standard.removeObject(forKey: ASRService.defaultsKey)
        baseURLField.stringValue = ASRService.defaultBaseURL.absoluteString
        syncPresetSelection(for: baseURLField.stringValue)
        // Also reset diarization endpoint + auto toggle to their defaults.
        UserDefaults.standard.removeObject(forKey: DiarizationService.defaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.diarizationAutoIdentifyKey)
        diarizationField.stringValue = DiarizationService.defaultBaseURL.absoluteString
        diarizationAutoToggle.state = .off
        // Reset token override → fall back to compiled default.
        UserDefaults.standard.removeObject(forKey: APIAuth.defaultsKey)
        apiTokenField.stringValue = ""
        updatePreview()
        statusLabel.stringValue = "已恢复默认地址，新地址已生效。"
        statusLabel.textColor = .systemGreen
        window.makeFirstResponder(baseURLField)
        onSaved?()
    }

    @objc private func saveAndClose() {
        do {
            // Validate BOTH URLs BEFORE committing either (atomic save — code MINOR): a malformed
            // diarization field must not leave ASR already mutated while the red error implies nothing saved.
            let normalizedURL = try ASRService.normalizedBaseURL(from: baseURLField.stringValue)
            let diarNormalized = try DiarizationService.normalizedBaseURL(from: diarizationField.stringValue)

            let normalizedString = normalizedURL.absoluteString
            if normalizedURL == ASRService.defaultBaseURL {
                UserDefaults.standard.removeObject(forKey: ASRService.defaultsKey)
            } else {
                UserDefaults.standard.set(normalizedString, forKey: ASRService.defaultsKey)
            }
            baseURLField.stringValue = normalizedString
            syncPresetSelection(for: normalizedString)

            // —— Persist diarization endpoint (validated above) + auto-identify toggle ——
            if diarNormalized == DiarizationService.defaultBaseURL {
                UserDefaults.standard.removeObject(forKey: DiarizationService.defaultsKey)
            } else {
                UserDefaults.standard.set(diarNormalized.absoluteString, forKey: DiarizationService.defaultsKey)
            }
            diarizationField.stringValue = diarNormalized.absoluteString
            UserDefaults.standard.set(diarizationAutoToggle.state == .on, forKey: Self.diarizationAutoIdentifyKey)

            // —— Persist API auth token override (trimmed; empty → fall back to compiled default) ——
            let trimmedToken = apiTokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedToken.isEmpty {
                UserDefaults.standard.removeObject(forKey: APIAuth.defaultsKey)
            } else {
                UserDefaults.standard.set(trimmedToken, forKey: APIAuth.defaultsKey)
            }
            apiTokenField.stringValue = trimmedToken

            updatePreview()
            statusLabel.stringValue = "已保存，新地址已生效。可继续留在此处检查预览，或从菜单点击“检查 ASR 服务”验证连接。"
            statusLabel.textColor = .systemGreen
            onSaved?()
            window.makeFirstResponder(baseURLField)
        } catch {
            statusLabel.stringValue = error.localizedDescription
            statusLabel.textColor = .systemRed
            window.makeFirstResponder(baseURLField)
        }
    }

    private func updatePreview() {
        let rawValue = baseURLField.stringValue
        do {
            let normalizedURL = try ASRService.normalizedBaseURL(from: rawValue)
            let config = ASREndpointConfig(
                baseURL: normalizedURL,
                transcriptionURL: derivedURL(from: normalizedURL, path: ASRService.transcriptionPath),
                healthURL: derivedURL(from: normalizedURL, path: ASRService.healthPath)
            )
            transcriptionPreviewLabel.stringValue = "转写接口: \(config.transcriptionURL.absoluteString)"
            healthPreviewLabel.stringValue = "健康检查: \(config.healthURL.absoluteString)"
            statusLabel.stringValue = "保存后会同时用于普通转写和会议转写；如需连通性验证，请从菜单点击“检查 ASR 服务”。"
            statusLabel.textColor = .secondaryLabelColor
        } catch {
            transcriptionPreviewLabel.stringValue = "转写接口: -"
            healthPreviewLabel.stringValue = "健康检查: -"
            if !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                statusLabel.stringValue = error.localizedDescription
                statusLabel.textColor = .systemRed
            } else {
                statusLabel.stringValue = "留空时将使用默认本地地址（http://127.0.0.1:19527）。"
                statusLabel.textColor = .secondaryLabelColor
            }
        }
    }

    private func syncPresetSelection(for baseURLString: String) {
        let normalizedCurrent = (try? ASRService.normalizedBaseURL(from: baseURLString).absoluteString) ?? baseURLString
        let matchedPreset = Preset.allCases.first { preset in
            guard let presetBaseURL = preset.baseURLString else { return false }
            return presetBaseURL == normalizedCurrent
        } ?? .custom

        if let item = presetPopup.itemArray.first(where: { $0.title == matchedPreset.rawValue }) {
            presetPopup.select(item)
        }
    }

    private func selectedPreset() -> Preset? {
        guard let title = presetPopup.selectedItem?.title else { return nil }
        return Preset(rawValue: title)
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

    private func derivedURL(from baseURL: URL, path: String) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let basePath = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.percentEncodedPath = basePath.isEmpty ? path : "/\(basePath)\(path)"
        return components.url ?? baseURL.appendingPathComponent(String(path.dropFirst()))
    }
}
