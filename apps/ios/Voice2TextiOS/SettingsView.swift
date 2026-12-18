import SwiftUI

struct SettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var aiRefineEnabled = SharedDefaults.shared.aiRefineEnabled
    @State private var diarizationEnabled = SharedDefaults.shared.diarizationEnabled
    @State private var diarizationAutoIdentify = SharedDefaults.shared.diarizationAutoIdentify
    @State private var apiAuthToken = SharedDefaults.shared.apiAuthToken ?? ""
    @State private var webDAVConfiguration = WebDAVConfigurationStore.shared.load()
    @State private var webDAVSyncState = WebDAVSyncStateStore.shared.load()
    @State private var isRunningWebDAVSync = false
    @State private var isRunningWebDAVRestore = false
    @State private var showWebDAVRestoreConfirmation = false
    @State private var refreshToken = 0
    @State private var isRunningiCloudSync = false
    @State private var showiCloudErrorDetailAlert = false
    @State private var showiCloudPushAllDoneAlert = false
    @State private var showiCloudPushAllFailedAlert = false
    @State private var iCloudPushAllDoneCount: Int = 0
    @State private var iCloudPushAllFailedMessage: String = ""
    @StateObject private var iCloudService = iCloudSyncService.shared

    private static let iCloudRelativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale.current
        f.unitsStyle = .short
        return f
    }()

    private static let iCloudAbsoluteFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale.current
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private var templateSummary: String {
        SharedDefaults.shared.customRefineTemplate == nil ? "默认模板" : "自定义模板"
    }

    private var llmConfig: LLMRuntimeConfig {
        LLMService.shared.currentConfig
    }

    private var llmSourceSummary: String {
        LLMService.shared.configurationSource.summary
    }

    private var baseURLSummary: String {
        guard !llmConfig.baseURL.isEmpty else { return "未配置" }
        if let components = URLComponents(string: llmConfig.baseURL), let host = components.host {
            return host
        }
        return llmConfig.baseURL.count > 28 ? String(llmConfig.baseURL.prefix(28)) + "..." : llmConfig.baseURL
    }

    private var asrSourceSummary: String {
        ASRService.endpointSource.summary
    }

    private var asrBaseURLSummary: String {
        let base = ASRService.currentBaseURL
        guard !base.isEmpty else { return "未配置" }
        if let c = URLComponents(string: base), let host = c.host { return host }
        return base.count > 28 ? String(base.prefix(28)) + "…" : base
    }

    private var diarizationSourceSummary: String {
        DiarizationService.endpointSource.summary
    }

    private var diarizationBaseURLSummary: String {
        let base = DiarizationService.currentBaseURLString
        guard !base.isEmpty else { return "未配置" }
        if let c = URLComponents(string: base), let host = c.host {
            if let port = c.port { return "\(host):\(port)" }
            return host
        }
        return base.count > 28 ? String(base.prefix(28)) + "…" : base
    }

    private var webDAVBaseURLSummary: String {
        guard !webDAVConfiguration.baseURL.isEmpty else { return "未配置" }
        if let components = URLComponents(string: webDAVConfiguration.baseURL), let host = components.host {
            return host
        }
        return webDAVConfiguration.baseURL
    }

    private var webDAVStatusSummary: String {
        if !webDAVConfiguration.isComplete {
            return "未配置"
        }
        if isRunningWebDAVRestore || (webDAVSyncState.status == .syncing && webDAVSyncState.currentOperation == .restore) {
            return "合并中"
        }
        if isRunningWebDAVSync || webDAVSyncState.status == .syncing {
            return "同步中"
        }
        switch webDAVSyncState.status {
        case .unconfigured:
            return "未配置"
        case .pendingInitialSync:
            return "待首次上传"
        case .success:
            if let date = webDAVSyncState.lastSuccessfulSyncAt {
                return "上次上传：\(Self.settingsTimestampFormatter.string(from: date))"
            }
            if let date = webDAVSyncState.lastRestoreAt {
                return "上次合并：\(Self.settingsTimestampFormatter.string(from: date))"
            }
            return "空闲"
        case .failure:
            return "最近操作失败"
        case .syncing:
            return "同步中"
        }
    }

    private var webDAVLastResultSummary: String? {
        guard webDAVConfiguration.isComplete else { return nil }
        var lines: [String] = []
        if let uploadAt = webDAVSyncState.lastSuccessfulSyncAt {
            lines.append("最近上传：\(Self.settingsTimestampFormatter.string(from: uploadAt))")
        }
        if let restoreAt = webDAVSyncState.lastRestoreAt {
            lines.append("最近合并：\(Self.settingsTimestampFormatter.string(from: restoreAt))")
        }
        lines.append("待上传 \(webDAVSyncState.pendingUploadTaskCount) 项，待删除 \(webDAVSyncState.pendingDeleteTaskCount) 项")

        if let failure = webDAVSyncState.lastErrorSummary,
           webDAVSyncState.status == .failure {
            lines.append("最近问题：\(failure)")
        } else if webDAVSyncState.status == .pendingInitialSync {
            lines.append("配置已保存，但还没有把现有本机数据完整上传到云端。")
        }

        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private var webDAVModuleSummary: String {
        webDAVSyncState.moduleResults
            .filter { result in
                // 隐藏 meetingAudio 在 restore 场景下恒为全 0 的误导行；
                // upload 场景下 uploadedCount > 0 时仍会展示。
                if result.module == .meetingAudio {
                    return result.uploadedCount > 0
                        || result.deletedCount > 0
                        || result.restoredCount > 0
                        || result.failedCount > 0
                }
                return true
            }
            .sorted { $0.module.rawValue < $1.module.rawValue }
            .map {
                "\($0.module.displayName) 上传 \($0.uploadedCount) / 删除 \($0.deletedCount) / 新增 \($0.restoredCount) / 失败 \($0.failedCount)"
            }
            .joined(separator: " · ")
    }

    private var webDAVScopeSummary: String {
        "涵盖输入记录、会议元数据、会议音频和语音备忘；不包含 transcript.txt / summary.md 导出文件。"
    }

    fileprivate static let settingsTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    aiRefineCard
                    serviceCard
                    asrServiceCard
                    diarizationServiceCard
                    iCloudCard
                    webDAVCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .id(refreshToken)
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear(perform: refreshSettings)
            .onAppear(perform: startObservingSharedSettings)
            .onDisappear(perform: stopObservingSharedSettings)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    refreshSettings()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .webDAVConfigurationDidChange)) { _ in
                refreshSettings()
            }
            .onReceive(NotificationCenter.default.publisher(for: .webDAVSyncStateDidChange)) { _ in
                refreshSettings()
            }
        }
    }

    private var aiRefineCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("AI 润色")
                        .font(.headline)
                    Text(aiRefineEnabled ? "转写结果会先整理为更自然的书面表达" : "关闭后直接输出原始转写内容")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("AI 润色", isOn: $aiRefineEnabled)
                    .labelsHidden()
                    .tint(.blue)
                    .accessibilityIdentifier("SettingsAIRefineToggle")
                    .onChange(of: aiRefineEnabled) { _, newValue in
                        SharedDefaults.shared.aiRefineEnabled = newValue
                        DarwinNotificationCenter.post(DarwinNotificationCenter.sharedSettingsChanged)
                    }
            }

            Divider()

            NavigationLink {
                RefineTemplateSettingsView {
                    refreshSettings()
                }
            } label: {
                settingsRow(
                    icon: "text.badge.star",
                    title: "润色模板",
                    subtitle: "必须保留 {{TRANSCRIPT}} 占位符",
                    trailing: templateSummary
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("SettingsTemplateRow")
        }
        .cardStyle()
    }

    private var serviceCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("AI 服务")
                    .font(.headline)
                Text("管理 AI 润色与摘要使用的模型配置。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 10) {
                summaryLine(title: "当前来源", value: llmSourceSummary)
                summaryLine(title: "服务地址", value: baseURLSummary)
                summaryLine(title: "模型名称", value: llmConfig.model)
            }

            Divider()

            NavigationLink {
                LLMConfigurationView {
                    refreshSettings()
                }
            } label: {
                settingsRow(
                    icon: "server.rack",
                    title: "AI 模型配置",
                    subtitle: "配置 AI 润色与摘要使用的地址、模型和密钥",
                    trailing: llmSourceSummary
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("SettingsLLMConfigRow")
        }
        .cardStyle()
    }

    private var asrServiceCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("ASR 转写服务")
                    .font(.headline)
                Text("配置语音转文字使用的服务地址；填写后所有转写都走该地址。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 10) {
                summaryLine(title: "当前来源", value: asrSourceSummary)
                summaryLine(title: "服务地址", value: asrBaseURLSummary)
            }

            SettingsSecureField(
                title: "访问令牌 (API Token)",
                text: $apiAuthToken,
                placeholder: "留空使用内置默认令牌",
                identifier: "SettingsAPITokenField"
            )
            .onChange(of: apiAuthToken) { _, newValue in
                SharedDefaults.shared.apiAuthToken = newValue
            }
            Text("转写与说话人识别服务共用此令牌；留空使用内置默认令牌。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            NavigationLink {
                ASRConfigurationView {
                    refreshSettings()
                }
            } label: {
                settingsRow(
                    icon: "waveform",
                    title: "转写服务地址",
                    subtitle: "配置语音转写服务的地址，服务器搬迁无需更新 App",
                    trailing: asrSourceSummary
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("SettingsASRConfigRow")

            Button {
                checkASRHealth()
            } label: {
                settingsRow(
                    icon: "waveform.badge.magnifyingglass",
                    title: "检查 ASR 转写服务",
                    subtitle: "验证语音转写服务是否可连接",
                    trailing: "",
                    showsChevron: false
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("SettingsCheckConnectionButton")
        }
        .cardStyle()
    }

    private var diarizationServiceCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("说话人识别")
                        .font(.headline)
                    Text("自动区分会议录音中的不同说话人，并可手动命名。需要本机运行说话人识别服务（默认 127.0.0.1:19528）；模拟器可直连本机，iPhone 真机需填可达的局域网/Tailscale 地址，公网需 HTTPS。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("说话人识别", isOn: $diarizationEnabled)
                    .labelsHidden()
                    .tint(.indigo)
                    .accessibilityIdentifier("SettingsDiarizationToggle")
                    .onChange(of: diarizationEnabled) { _, newValue in
                        SharedDefaults.shared.diarizationEnabled = newValue
                    }
            }

            if diarizationEnabled {
                VStack(spacing: 10) {
                    summaryLine(title: "当前来源", value: diarizationSourceSummary)
                    summaryLine(title: "服务地址", value: diarizationBaseURLSummary)
                }

                Toggle(isOn: $diarizationAutoIdentify) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("录音结束后自动识别")
                            .font(.subheadline.weight(.medium))
                        Text("打开会议详情时若尚未识别则自动开始")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.indigo)
                .accessibilityIdentifier("SettingsDiarizationAutoToggle")
                .onChange(of: diarizationAutoIdentify) { _, newValue in
                    SharedDefaults.shared.diarizationAutoIdentify = newValue
                }

                Divider()

                NavigationLink {
                    DiarizationConfigurationView {
                        refreshSettings()
                    }
                } label: {
                    settingsRow(
                        icon: "person.2.wave.2",
                        title: "说话人识别服务地址",
                        subtitle: "配置说话人识别服务的地址（默认 http://127.0.0.1:19528）",
                        trailing: diarizationSourceSummary
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("SettingsDiarizationConfigRow")

                Button {
                    checkDiarizationHealth()
                } label: {
                    settingsRow(
                        icon: "person.crop.circle.badge.questionmark",
                        title: "检查说话人识别服务",
                        subtitle: "验证说话人识别服务是否可连接",
                        trailing: "",
                        showsChevron: false
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("SettingsCheckDiarizationButton")
            }
        }
        .cardStyle()
    }

    private var iCloudCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("iCloud 同步")
                    .font(.headline)
                Text("iCloud 同步会自动备份会议录音、语音备忘和语音输入历史到您的 iCloud 账户。当前仅会议录音生效，其余项即将上线。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 10) {
                summaryLine(title: "状态", value: iCloudStatusSummary)
                    .accessibilityIdentifier("SettingsiCloudStatusRow")

                if let errMsg = iCloudService.lastErrorMessage, !errMsg.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.red)
                        Text("上次合并失败")
                            .font(.caption)
                            .foregroundStyle(Color.red)
                        Spacer()
                        Button {
                            showiCloudErrorDetailAlert = true
                        } label: {
                            Label("查看详情", systemImage: "info.circle")
                                .font(.caption)
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .accessibilityIdentifier("SettingsiCloudErrorDetailButton")
                    }
                    .padding(.top, -4)
                }

                summaryLine(title: "上次合并", value: iCloudLastSyncDisplay)
                    .accessibilityIdentifier("SettingsiCloudLastSyncRow")
                summaryLine(title: "已用空间", value: iCloudCapacityDisplay)
                    .accessibilityIdentifier("SettingsiCloudCapacityRow")
            }

            SettingsMessageCard(
                text: iCloudMessageText,
                color: iCloudMessageColor,
                systemImage: iCloudMessageSymbol,
                identifier: "SettingsiCloudStatusCard"
            )

            if case .available = iCloudService.availability {
                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动同步")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("iCloud 变化时自动合并到本机")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("自动同步", isOn: Binding(
                        get: { iCloudService.isAutoSyncEnabled },
                        set: { iCloudService.setAutoSyncEnabled($0) }
                    ))
                    .labelsHidden()
                    .tint(.blue)
                    .accessibilityIdentifier("SettingsiCloudAutoSyncToggle")
                }
                .padding(.vertical, 4)

                Button {
                    syncICloudNow()
                } label: {
                    settingsRow(
                        icon: "arrow.triangle.2.circlepath.icloud",
                        title: "从 iCloud 合并到本机",
                        subtitle: "把 iCloud 上独有的会议、语音备忘和输入记录追加到本机；本机已有的不会被覆盖",
                        trailing: isRunningiCloudSync ? "合并中" : "",
                        showsChevron: false
                    )
                }
                .buttonStyle(.plain)
                // 三门保险：isRunningiCloudSync 防 view 层重入；anySyncRunning 同时覆盖
                // service.syncState == .syncing 与 service.pushAllState == .running，
                // 避免 manual merge 与 push-all 并发互踩。
                .disabled(isRunningiCloudSync || anySyncRunning)
                .accessibilityIdentifier("SettingsiCloudSyncButton")

                Button {
                    pushAllToICloudNow()
                } label: {
                    iCloudPushAllRow
                }
                .buttonStyle(.plain)
                // 与上方 manual merge 共用守卫：任一路径 running 时双方都禁用。
                .disabled(anySyncRunning)
                .accessibilityIdentifier("SettingsiCloudPushAllButton")
            }
        }
        .cardStyle()
        .accessibilityIdentifier("SettingsiCloudCard")
        .onChange(of: iCloudService.syncState) { _, newValue in
            handleiCloudSyncStateChange(newValue)
        }
        .onChange(of: iCloudService.pushAllState) { _, newValue in
            handleiCloudPushAllStateChange(newValue)
        }
        .onAppear {
            Task { await iCloudSyncService.shared.refreshUsedBytes() }
        }
        .alert("iCloud 合并失败", isPresented: $showiCloudErrorDetailAlert) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(iCloudService.lastErrorMessage ?? "")
        }
        .alert("推送完成", isPresented: $showiCloudPushAllDoneAlert) {
            Button("好的", role: .cancel) {
                iCloudService.acknowledgePushAllState()
            }
        } message: {
            Text("已推送 \(iCloudPushAllDoneCount) 条记录到 iCloud")
        }
        .alert("推送失败", isPresented: $showiCloudPushAllFailedAlert) {
            Button("好的", role: .cancel) {
                iCloudService.acknowledgePushAllState()
            }
        } message: {
            Text("推送失败：\(iCloudPushAllFailedMessage)")
        }
    }

    /// 两个同步按钮共用的互斥守卫：manual merge 或 push-all 任意一个 running 时
    /// 都禁用对方，避免 view 层并发触发两条 actor 路径产生交错日志/资源竞争。
    private var anySyncRunning: Bool {
        if iCloudService.syncState == .syncing { return true }
        if case .running = iCloudService.pushAllState { return true }
        return false
    }

    @ViewBuilder
    private var iCloudPushAllRow: some View {
        switch iCloudService.pushAllState {
        case .running(let scanned, _):
            HStack(spacing: 12) {
                Image(systemName: "icloud.and.arrow.up")
                    .foregroundStyle(.blue)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在推送…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("把本机所有未同步的旧数据推到 iCloud（首次启用 iCloud 时使用）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("(\(scanned) 条)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ProgressView()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        default:
            settingsRow(
                icon: "icloud.and.arrow.up",
                title: "推送本机全部到 iCloud",
                subtitle: "把本机所有未同步的旧数据推到 iCloud（首次启用 iCloud 时使用）",
                trailing: "",
                showsChevron: false
            )
        }
    }

    private var iCloudLastSyncDisplay: String {
        guard case .available = iCloudService.availability else { return "—" }
        guard let date = iCloudService.lastSyncedAt else { return "未同步" }
        let now = Date()
        let interval = now.timeIntervalSince(date)
        if interval < 60 { return "刚刚" }
        // 超过 7 天回退绝对日期，避免"3 个月前"等模糊感
        if interval > 7 * 24 * 3600 {
            return Self.iCloudAbsoluteFormatter.string(from: date)
        }
        return Self.iCloudRelativeFormatter.localizedString(for: date, relativeTo: now)
    }

    private var iCloudCapacityDisplay: String {
        guard case .available = iCloudService.availability else { return "—" }
        guard let bytes = iCloudService.usedBytes else { return "计算中…" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var iCloudStatusSummary: String {
        switch iCloudService.availability {
        case .unknown, .bootstrapping:
            return "正在检查…"
        case .available:
            return "已连接"
        case .accountUnavailable:
            return "未登录 iCloud"
        case .containerUnavailable:
            return "容器不可用"
        }
    }

    private var iCloudMessageText: String {
        switch iCloudService.availability {
        case .unknown, .bootstrapping:
            return "正在检查 iCloud 状态…"
        case .available:
            return "已连接 iCloud\n容器：iCloud.com.example.lingnanvoice.ios"
        case .accountUnavailable:
            return "未登录 iCloud\n请在 iOS 设置中登录 iCloud 账户。"
        case .containerUnavailable(let reason):
            // Debug reason intentionally NOT shown to end users; logged for diagnostics only.
            NSLog("[iCloud] container unavailable: %@", reason)
            return "iCloud 容器不可用\n请重启 App 或检查 iCloud 设置。"
        }
    }

    private var iCloudMessageColor: Color {
        switch iCloudService.availability {
        case .available:
            return .green
        case .accountUnavailable, .containerUnavailable:
            return .orange
        case .unknown, .bootstrapping:
            return .secondary
        }
    }

    private var iCloudMessageSymbol: String {
        switch iCloudService.availability {
        case .available:
            return "checkmark.icloud.fill"
        case .accountUnavailable:
            return "icloud.slash"
        case .containerUnavailable:
            return "exclamationmark.icloud.fill"
        case .unknown, .bootstrapping:
            return "icloud"
        }
    }

    private var webDAVCard: some View {
            VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("WebDAV 同步")
                    .font(.headline)
                Text("单设备云完成：本机先保存，再尽量把记录与删除动作同步到 WebDAV；恢复时自动合并云端与本机记录，本机已有的数据不会被覆盖。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 10) {
                summaryLine(title: "同步状态", value: webDAVStatusSummary)
                summaryLine(title: "服务地址", value: webDAVBaseURLSummary)
                summaryLine(title: "待处理队列", value: "上传 \(webDAVSyncState.pendingUploadTaskCount) / 删除 \(webDAVSyncState.pendingDeleteTaskCount)")
                summaryLine(title: "最近操作", value: currentOperationSummary)
            }

            if let webDAVLastResultSummary {
                SettingsMessageCard(
                    text: webDAVLastResultSummary,
                    color: webDAVSyncState.status == .failure ? .red : (webDAVSyncState.status == .pendingInitialSync ? .orange : .green),
                    systemImage: webDAVSyncState.status == .failure ? "exclamationmark.triangle.fill" : (webDAVSyncState.status == .pendingInitialSync ? "clock.fill" : "checkmark.circle.fill"),
                    identifier: "SettingsWebDAVStatusCard"
                )
            }

            SettingsMessageCard(
                text: webDAVScopeSummary,
                color: .blue,
                systemImage: "externaldrive.connected.to.line.below",
                identifier: "SettingsWebDAVScopeCard"
            )

            SettingsMessageCard(
                text: webDAVModuleSummary.isEmpty ? "最近模块结果会显示在这里。" : "最近结果：\(webDAVModuleSummary)",
                color: .blue,
                systemImage: "shippingbox.fill",
                identifier: "SettingsWebDAVModuleSummaryCard"
            )

            Divider()

            NavigationLink {
                WebDAVConfigurationView {
                    refreshSettings()
                }
            } label: {
                settingsRow(
                    icon: "externaldrive.connected.to.line.below",
                    title: "WebDAV 配置",
                    subtitle: "保存地址、账号和密码；密码仅保存在本机 Keychain",
                    trailing: webDAVConfiguration.isComplete ? "已配置" : "未配置"
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("SettingsWebDAVConfigRow")

            Button {
                syncWebDAVNow()
            } label: {
                settingsRow(
                    icon: "arrow.trianglehead.2.clockwise.rotate.90",
                    title: "立即上传同步",
                    subtitle: webDAVConfiguration.isComplete ? "处理待上传与待删除队列，并补齐当前本机持久化记录" : "请先完成 WebDAV 配置",
                    trailing: isRunningWebDAVSync ? "同步中" : "",
                    showsChevron: false
                )
            }
            .buttonStyle(.plain)
            .disabled(!webDAVConfiguration.isComplete || isRunningWebDAVSync || webDAVSyncState.status == .syncing)
            .accessibilityIdentifier("SettingsWebDAVUploadNowButton")

            Button {
                showWebDAVRestoreConfirmation = true
            } label: {
                settingsRow(
                    icon: "arrow.down.doc",
                    title: "从云端合并到本机",
                    subtitle: webDAVConfiguration.isComplete ? "把云端独有的记录追加到本机，本机已有的不会被覆盖，也不会回写云端" : "请先完成 WebDAV 配置",
                    trailing: isRunningWebDAVRestore ? "合并中" : "",
                    showsChevron: false
                )
            }
            .buttonStyle(.plain)
            .disabled(!webDAVConfiguration.isComplete || isRunningWebDAVRestore || isRunningWebDAVSync || webDAVSyncState.status == .syncing)
            .accessibilityIdentifier("SettingsWebDAVRestoreButton")
        }
        .cardStyle()
        .confirmationDialog(
            "从 WebDAV 合并到本机",
            isPresented: $showWebDAVRestoreConfirmation,
            titleVisibility: .visible
        ) {
            Button("开始合并") {
                restoreWebDAVNow()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会把云端独有的输入记录、会议、语音备忘追加到本机；本机已有的同名记录保留本地版本，不修改云端。")
                .accessibilityIdentifier("WebDAVRestoreConfirmationDialog")
        }
    }

    private func refreshSettings() {
        aiRefineEnabled = SharedDefaults.shared.aiRefineEnabled
        diarizationEnabled = SharedDefaults.shared.diarizationEnabled
        diarizationAutoIdentify = SharedDefaults.shared.diarizationAutoIdentify
        apiAuthToken = SharedDefaults.shared.apiAuthToken ?? ""
        LLMService.shared.reloadConfigurationFromStorage()
        webDAVConfiguration = WebDAVConfigurationStore.shared.load()
        webDAVSyncState = WebDAVSyncStateStore.shared.load()
        refreshToken += 1
    }

    private func settingsRow(
        icon: String,
        title: String,
        subtitle: String,
        trailing: String,
        showsChevron: Bool = true
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.blue)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !trailing.isEmpty {
                Text(trailing)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func summaryLine(title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }

    private func startObservingSharedSettings() {
        DarwinNotificationCenter.observe(DarwinNotificationCenter.sharedSettingsChanged) {
            DispatchQueue.main.async {
                refreshSettings()
            }
        }
        DarwinNotificationCenter.observe(DarwinNotificationCenter.llmConfigurationChanged) {
            DispatchQueue.main.async {
                refreshSettings()
            }
        }
    }

    private func stopObservingSharedSettings() {
        DarwinNotificationCenter.removeObserver(DarwinNotificationCenter.sharedSettingsChanged)
        DarwinNotificationCenter.removeObserver(DarwinNotificationCenter.llmConfigurationChanged)
    }

    private func syncWebDAVNow() {
        guard webDAVConfiguration.isComplete else { return }
        isRunningWebDAVSync = true
        Task {
            defer {
                Task { @MainActor in
                    isRunningWebDAVSync = false
                    refreshSettings()
                }
            }
            do {
                _ = try await WebDAVSyncCoordinator.shared.syncNow()
            } catch {
                await MainActor.run {
                    showAlert(title: "WebDAV 同步失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func restoreWebDAVNow() {
        guard webDAVConfiguration.isComplete else { return }
        isRunningWebDAVRestore = true
        Task {
            defer {
                Task { @MainActor in
                    isRunningWebDAVRestore = false
                    refreshSettings()
                }
            }
            do {
                let resultState = try await WebDAVSyncCoordinator.shared.restoreFromWebDAV()
                await MainActor.run {
                    presentRestoreSuccessToast(state: resultState)
                }
            } catch {
                await MainActor.run {
                    showAlert(title: "WebDAV 合并失败", message: "\(error.localizedDescription)\n\n本机数据未变动，可稍后重试。")
                }
            }
        }
    }

    private func syncICloudNow() {
        guard case .available = iCloudService.availability else { return }
        guard !isRunningiCloudSync else { return }
        isRunningiCloudSync = true
        Task {
            await iCloudService.performManualSync()
            await MainActor.run {
                isRunningiCloudSync = false
                refreshSettings()
            }
        }
    }

    private func pushAllToICloudNow() {
        guard case .available = iCloudService.availability else { return }
        if case .running = iCloudService.pushAllState { return }
        Task {
            await iCloudService.pushAllLocalData()
            await MainActor.run {
                refreshSettings()
            }
        }
    }

    @MainActor
    private func handleiCloudPushAllStateChange(_ state: PushAllState) {
        switch state {
        case .done(let pushed):
            iCloudPushAllDoneCount = pushed
            showiCloudPushAllDoneAlert = true
        case .failed(let msg):
            iCloudPushAllFailedMessage = msg
            showiCloudPushAllFailedAlert = true
        case .idle, .running:
            break
        }
    }

    @MainActor
    private func handleiCloudSyncStateChange(_ state: iCloudSyncState) {
        switch state {
        case .done(let result):
            presentiCloudMergeSuccessToast(result: result)
            iCloudService.acknowledgeSyncState()
        case .failed(let message):
            showAlert(title: "iCloud 同步失败", message: "\(message)\n\n本机数据未变动，可稍后重试。")
            iCloudService.acknowledgeSyncState()
        case .idle, .syncing:
            break
        }
    }

    @MainActor
    private func presentiCloudMergeSuccessToast(result: MergeResult) {
        let total = result.totalAdded
        let skipped = result.totalSkipped
        let text: String
        if total > 0 && skipped > 0 {
            text = "已合并 \(total) 条云端记录到本机（\(skipped) 条已存在）"
        } else if total > 0 {
            text = "已合并 \(total) 条云端记录到本机"
        } else {
            text = "本机已包含所有云端记录"
        }
        ToastCenter.shared.show(text, style: .success, dedupKey: "icloud-merge-summary")
    }

    private var currentOperationSummary: String {
        switch webDAVSyncState.currentOperation {
        case .idle:
            return "空闲"
        case .upload:
            return "上传"
        case .restore:
            return "合并"
        case .delete:
            return "删除"
        case .mixed:
            return "上传+删除"
        }
    }

    private func checkASRHealth() {
        Task {
            do {
                let (status, model) = try await ASRService.checkHealth()
                await MainActor.run {
                    showAlert(title: "ASR 转写服务连接正常", message: "状态：\(status)\n模型：\(model)")
                }
            } catch {
                await MainActor.run {
                    showAlert(title: "ASR 转写服务连接失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func checkDiarizationHealth() {
        Task {
            do {
                let health = try await DiarizationService.checkHealth()
                let modelInfo = health.model_loaded == true ? "模型已加载" : "模型未加载"
                await MainActor.run {
                    showAlert(title: "说话人识别服务连接正常",
                              message: "状态：\(health.status)\n\(modelInfo)")
                }
            } catch {
                await MainActor.run {
                    showAlert(title: "说话人识别服务连接失败", message: error.localizedDescription)
                }
            }
        }
    }

    @MainActor
    private func presentRestoreSuccessToast(state: WebDAVSyncState) {
        // 聚合 dictation + meetings + voiceMemos 三个 module（meetingAudio 不计；
        // 它的 restoredCount 在新合并策略下恒为 0，音频随 meetings 子目录搬运）。
        let countedModules: Set<WebDAVModule> = [.dictation, .meetings, .voiceMemos]
        let counted = state.moduleResults.filter { countedModules.contains($0.module) }
        let restored = counted.reduce(0) { $0 + $1.restoredCount }
        let skipped = counted.reduce(0) { $0 + $1.skippedCount }

        let text: String
        if restored > 0 && skipped > 0 {
            text = "已合并 \(restored) 条云端记录到本机（\(skipped) 条已存在）"
        } else if restored > 0 {
            text = "已合并 \(restored) 条云端记录到本机"
        } else {
            text = "本机已包含所有云端记录"
        }
        ToastCenter.shared.show(text, style: .success, dedupKey: "webdav-restore-summary")
    }

    private func showAlert(title: String, message: String) {
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootVC = windowScene.windows.first?.rootViewController else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        rootVC.present(alert, animated: true)
    }
}

private struct RefineTemplateSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: () -> Void

    @State private var templateText = SharedDefaults.shared.customRefineTemplateDraft ?? LLMService.defaultRefineTemplate
    @State private var savedTemplateText = SharedDefaults.shared.customRefineTemplateDraft ?? LLMService.defaultRefineTemplate
    @State private var promptEditorError: String?
    @State private var editorWarningText: String?
    @State private var pendingPlaceholderInsertion = 0
    @State private var showDiscardChangesDialog = false
    @State private var showResetFeedback = false

    private var refineTemplateValidation: RefineTemplateValidationResult {
        LLMService.validateRefineTemplate(templateText)
    }

    private var hasUnsavedTemplateChanges: Bool {
        templateText != savedTemplateText
    }

    private var trimmedTemplateDraft: String {
        templateText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var draftUsesDefaultTemplate: Bool {
        trimmedTemplateDraft == LLMService.defaultRefineTemplate
    }

    private var draftStatusSummary: String {
        if trimmedTemplateDraft.isEmpty {
            return "空白草稿"
        }
        return draftUsesDefaultTemplate ? "默认模板" : "自定义模板"
    }

    var body: some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Label("{{TRANSCRIPT}} 代表本次识别出的原始转写文本。", systemImage: "curlybraces.square")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                Text("你可以决定原始转写插入的位置，并在前后追加风格、格式或约束。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("插入 {{TRANSCRIPT}}") {
                        pendingPlaceholderInsertion += 1
                    }
                    .font(.footnote.weight(.medium))
                    Spacer()
                    Text(draftStatusSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))

            if let warning = editorWarningText {
                SettingsMessageCard(text: warning, color: .orange, systemImage: "exclamationmark.circle.fill")
            }

            RefineTemplateEditor(
                text: $templateText,
                placeholder: "请输入完整润色模板\n\n必须包含 {{TRANSCRIPT}}",
                insertPlaceholderTrigger: pendingPlaceholderInsertion
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("SettingsTemplateEditor")

            if let error = promptEditorError ?? refineTemplateValidation.errorMessage {
                SettingsMessageCard(text: error, color: .red, systemImage: "exclamationmark.triangle.fill")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(draftUsesDefaultTemplate ? "当前保存后会回退到默认模板" : "当前保存后会覆盖现有润色模板")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if showResetFeedback {
                    Text("已恢复默认模板")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .navigationTitle("润色模板")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("返回") {
                    handleDismiss()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") {
                    saveTemplate()
                }
                .disabled(refineTemplateValidation != .valid && refineTemplateValidation != .empty)
                .accessibilityIdentifier("SettingsTemplateSaveButton")
            }
            ToolbarItem(placement: .bottomBar) {
                Button("恢复默认模板") {
                    templateText = LLMService.defaultRefineTemplate
                    promptEditorError = nil
                    showResetFeedback = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        await MainActor.run {
                            showResetFeedback = false
                        }
                    }
                }
            }
        }
        .confirmationDialog("放弃未保存的修改？", isPresented: $showDiscardChangesDialog, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) {
                dismiss()
            }
            Button("继续编辑", role: .cancel) {}
        }
        .onChange(of: templateText) { _, _ in
            promptEditorError = nil
        }
        .onAppear {
            let current = SharedDefaults.shared.customRefineTemplateDraft
            if let current, LLMService.validateRefineTemplate(current) != .valid {
                editorWarningText = "旧配置缺少 {{TRANSCRIPT}}，请补充后再保存"
            }
        }
    }

    private func handleDismiss() {
        if hasUnsavedTemplateChanges {
            showDiscardChangesDialog = true
        } else {
            dismiss()
        }
    }

    private func saveTemplate() {
        let trimmed = trimmedTemplateDraft
        let validation = LLMService.validateRefineTemplate(trimmed)
        switch validation {
        case .empty:
            SharedDefaults.shared.customRefineTemplate = nil
        case .valid:
            SharedDefaults.shared.customRefineTemplate = draftUsesDefaultTemplate ? nil : trimmed
        case .missingPlaceholder, .invalidPlaceholderFormat, .tooLong:
            promptEditorError = validation.errorMessage
            return
        }
        savedTemplateText = draftUsesDefaultTemplate ? LLMService.defaultRefineTemplate : trimmed
        onSave()
        dismiss()
    }
}

private struct LLMConfigurationView: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: () -> Void

    @State private var baseURL = SharedDefaults.shared.llmUserOverride().baseURL ?? ""
    @State private var model = SharedDefaults.shared.llmUserOverride().model ?? ""
    @State private var apiKey = SharedDefaults.shared.llmUserOverride().apiKey ?? ""
    @State private var savedDraft = SharedDefaults.shared.llmUserOverride()
    @State private var errorMessage: String?
    @State private var showDiscardChangesDialog = false
    @State private var isTestingConnection = false
    @State private var connectionTestMessage: String?
    @State private var connectionTestIsError = false
    @State private var connectionTestIsWarning = false
    @State private var testTask: Task<Void, Never>?

    private var envConfig: LLMRuntimeConfig {
        LLMService.shared.envBackedConfig
    }

    private var currentOverride: LLMUserOverride {
        LLMUserOverride(
            baseURL: normalized(baseURL),
            model: normalized(model),
            apiKey: normalized(apiKey)
        )
    }

    private var hasUnsavedChanges: Bool {
        currentOverride != savedDraft
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前来源：\(LLMService.shared.configurationSource.summary)")
                        .font(.subheadline.weight(.medium))
                    Text("留空后保存即可恢复 env 文件。保存后无需重启，后续摘要与 AI 润色会立即使用新配置。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                VStack(spacing: 12) {
                    SettingsTextField(
                        title: "服务地址",
                        text: $baseURL,
                        placeholder: envConfig.baseURL,
                        identifier: "LLMBaseURLField"
                    )
                    SettingsTextField(
                        title: "模型名称",
                        text: $model,
                        placeholder: envConfig.model,
                        identifier: "LLMModelField"
                    )
                    SettingsSecureField(
                        title: "API Key",
                        text: $apiKey,
                        placeholder: envConfig.apiKey.isEmpty ? "留空则沿用 env" : "env 已配置 API key",
                        identifier: "LLMApiKeyField"
                    )
                }
                .padding(16)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                if let errorMessage {
                    SettingsMessageCard(text: errorMessage, color: .red, systemImage: "exclamationmark.triangle.fill")
                }

                Button {
                    testLLMConnection()
                } label: {
                    HStack(spacing: 6) {
                        if isTestingConnection {
                            ProgressView().scaleEffect(0.8)
                        }
                        Text(isTestingConnection ? "检测中..." : "检测连接")
                        Spacer()
                    }
                }
                .disabled(isTestingConnection)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.blue)
                .accessibilityIdentifier("LLMCheckConnectionButton")

                if let connectionTestMessage {
                    SettingsMessageCard(
                        text: connectionTestMessage,
                        color: connectionTestIsError ? .red : (connectionTestIsWarning ? .orange : .green),
                        systemImage: connectionTestIsError ? "exclamationmark.triangle.fill" : (connectionTestIsWarning ? "exclamationmark.circle.fill" : "checkmark.circle.fill"),
                        identifier: connectionTestIsError ? "LLMConnectionFailureCard" : "LLMConnectionSuccessCard"
                    )
                }

                Button("清空为 env 草稿") {
                    baseURL = ""
                    model = ""
                    apiKey = ""
                    errorMessage = nil
                    connectionTestMessage = nil
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.blue)
            }
            .padding(16)
        }
        .navigationTitle("AI 模型配置")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("返回") {
                    handleDismiss()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") {
                    save()
                }
                .accessibilityIdentifier("LLMConfigSaveButton")
            }
        }
        .confirmationDialog("放弃未保存的修改？", isPresented: $showDiscardChangesDialog, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) {
                dismiss()
            }
            Button("继续编辑", role: .cancel) {}
        }
        .onChange(of: baseURL) { _, _ in errorMessage = nil; connectionTestMessage = nil }
        .onChange(of: model) { _, _ in errorMessage = nil; connectionTestMessage = nil }
        .onChange(of: apiKey) { _, _ in errorMessage = nil; connectionTestMessage = nil }
        .onAppear {
            let current = SharedDefaults.shared.llmUserOverride()
            baseURL = current.baseURL ?? ""
            model = current.model ?? ""
            apiKey = current.apiKey ?? ""
            savedDraft = current
            connectionTestMessage = nil
            errorMessage = nil
        }
        .onDisappear { testTask?.cancel() }
    }

    private func handleDismiss() {
        if hasUnsavedChanges {
            showDiscardChangesDialog = true
        } else {
            dismiss()
        }
    }

    private func save() {
        connectionTestMessage = nil
        if let normalizedURL = normalized(baseURL), LLMService.validateBaseURL(normalizedURL) == nil {
            errorMessage = "API 地址格式无效，请填写完整的 http:// 或 https:// 地址"
            return
        }

        let override = LLMUserOverride(
            baseURL: normalized(baseURL).flatMap(LLMService.validateBaseURL),
            model: normalized(model),
            apiKey: normalized(apiKey)
        )

        SharedDefaults.shared.saveLLMUserOverride(override)
        LLMService.shared.reloadConfigurationFromStorage()
        DarwinNotificationCenter.post(DarwinNotificationCenter.llmConfigurationChanged)
        // 强制从存储回读，确保 @State 与实际生效值一致
        let confirmed = SharedDefaults.shared.llmUserOverride()
        savedDraft = confirmed
        baseURL = confirmed.baseURL ?? ""
        model = confirmed.model ?? ""
        apiKey = confirmed.apiKey ?? ""
        onSave()
        dismiss()
    }

    private func normalized(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func testLLMConnection() {
        testTask?.cancel()
        isTestingConnection = true
        connectionTestMessage = nil
        errorMessage = nil

        let testBaseURL = normalized(baseURL) ?? envConfig.baseURL
        let testApiKey = normalized(apiKey) ?? envConfig.apiKey
        let testModel = normalized(model) ?? envConfig.model

        testTask = Task {
            let result = await LLMService.checkConnection(
                baseURL: testBaseURL,
                apiKey: testApiKey,
                model: testModel
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                isTestingConnection = false
                connectionTestIsWarning = false
                switch result {
                case .success:
                    connectionTestMessage = "连接成功，模型 \(testModel) 可用"
                    connectionTestIsError = false
                case .modelNotFound(let available):
                    let list = available.prefix(5).joined(separator: ", ")
                    connectionTestMessage = "连接正常，但模型 \(testModel) 不在列表中。可用：\(list)\(available.count > 5 ? " 等" : "")"
                    connectionTestIsError = false
                    connectionTestIsWarning = true
                case .unauthorized:
                    connectionTestMessage = "API Key 无效或无权限（HTTP 401/403）"
                    connectionTestIsError = true
                case .networkError(let error):
                    if (error as NSError).code == NSURLErrorTimedOut {
                        connectionTestMessage = "请求超时，请检查网络或服务地址"
                    } else {
                        connectionTestMessage = "网络连接失败：\(error.localizedDescription)"
                    }
                    connectionTestIsError = true
                case .httpError(let code, let body):
                    connectionTestMessage = "服务端错误 HTTP \(code)\(body.isEmpty ? "" : "：\(String(body.prefix(100)))")"
                    connectionTestIsError = true
                case .invalidURL:
                    connectionTestMessage = "服务地址格式无效"
                    connectionTestIsError = true
                case .invalidResponse:
                    connectionTestMessage = "服务响应格式异常（可能不是 OpenAI 兼容 API）"
                    connectionTestIsError = true
                }
            }
        }
    }
}

private struct ASRConfigurationView: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: () -> Void

    @State private var baseURL = SharedDefaults.shared.asrBaseURLOverride ?? ""
    @State private var savedDraft: String? = SharedDefaults.shared.asrBaseURLOverride
    @State private var errorMessage: String?
    @State private var showDiscardChangesDialog = false
    @State private var isTesting = false
    @State private var connectionTestMessage: String?
    @State private var connectionTestIsError = false
    @State private var testTask: Task<Void, Never>?

    private var hasUnsavedChanges: Bool {
        normalized(baseURL) != savedDraft
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前来源：\(ASRService.endpointSource.summary)")
                        .font(.subheadline.weight(.medium))
                    Text("填写 ASR 服务的 base 地址（如 https://example.com/asr/v1）。App 会自动拼出转写与健康检查地址。留空保存即恢复默认地址。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                VStack(spacing: 12) {
                    SettingsTextField(
                        title: "服务地址",
                        text: $baseURL,
                        placeholder: ASRService.defaultBaseURL,
                        identifier: "ASREndpointField"
                    )
                }
                .padding(16)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                if let errorMessage {
                    SettingsMessageCard(text: errorMessage, color: .red, systemImage: "exclamationmark.triangle.fill")
                }

                Button {
                    testASRConnection()
                } label: {
                    HStack(spacing: 6) {
                        if isTesting {
                            ProgressView().scaleEffect(0.8)
                        }
                        Text(isTesting ? "检测中…" : "检测连接")
                        Spacer()
                    }
                }
                .disabled(isTesting)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.blue)
                .accessibilityIdentifier("ASRCheckHealthButton")

                if let connectionTestMessage {
                    SettingsMessageCard(
                        text: connectionTestMessage,
                        color: connectionTestIsError ? .red : .green,
                        systemImage: connectionTestIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        identifier: connectionTestIsError ? "ASRConnectionFailureCard" : "ASRConnectionSuccessCard"
                    )
                }

                Button("清空为默认地址") {
                    baseURL = ""
                    errorMessage = nil
                    connectionTestMessage = nil
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.blue)
            }
            .padding(16)
        }
        .navigationTitle("转写服务地址")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("返回") {
                    handleDismiss()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") {
                    save()
                }
                .accessibilityIdentifier("ASRConfigSaveButton")
            }
        }
        .confirmationDialog("放弃未保存的修改？", isPresented: $showDiscardChangesDialog, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) {
                dismiss()
            }
            Button("继续编辑", role: .cancel) {}
        }
        .onChange(of: baseURL) { _, _ in errorMessage = nil; connectionTestMessage = nil }
        .onAppear {
            let current = SharedDefaults.shared.asrBaseURLOverride
            baseURL = current ?? ""
            savedDraft = current
            connectionTestMessage = nil
            errorMessage = nil
        }
        .onDisappear { testTask?.cancel() }
    }

    private func handleDismiss() {
        if hasUnsavedChanges {
            showDiscardChangesDialog = true
        } else {
            dismiss()
        }
    }

    private func save() {
        connectionTestMessage = nil

        let trimmed = normalized(baseURL)
        let finalBase: String?
        var didStrip = false
        if let trimmed {
            // validateBaseURL 仅做「格式是否合法」的守门判断；归一统一走 ASRService.normalizedBase
            // （写入值与运行时解析值共用同一 normalize 单一入口，避免两套 normalize 规则并存）。
            guard LLMService.validateBaseURL(trimmed) != nil,
                  let normalizedBase = ASRService.normalizedBase(trimmed) else {
                errorMessage = "服务地址格式无效，请填写完整的 http:// 或 https:// 地址"
                return
            }
            let sanitized = ASRService.sanitizeBase(normalizedBase)
            finalBase = sanitized.base
            didStrip = sanitized.didStrip
        } else {
            finalBase = nil
        }

        SharedDefaults.shared.asrBaseURLOverride = finalBase
        // 回读确认，确保 @State 与实际生效值一致
        let confirmed = SharedDefaults.shared.asrBaseURLOverride
        baseURL = confirmed ?? ""
        savedDraft = confirmed

        onSave()
        // 软纠正提示用跨页可见的全局 toast（dismiss 后设置页仍可见），
        // 避免设页内 connectionTestMessage 随视图销毁而用户永远看不到。
        if didStrip {
            ToastCenter.shared.show(
                "已识别为转写完整路径，已自动转换为服务地址",
                style: .success,
                dedupKey: "asr-endpoint-sanitized"
            )
        }
        dismiss()
    }

    private func testASRConnection() {
        testTask?.cancel()
        connectionTestMessage = nil
        errorMessage = nil

        // 非空时先按 save() 同一守门规则校验格式；非法直接给提示，不发请求。
        // 留空时仍允许检测默认端点。
        if let trimmed = normalized(baseURL), LLMService.validateBaseURL(trimmed) == nil {
            errorMessage = "服务地址格式无效，请填写完整的 http:// 或 https:// 地址"
            return
        }

        isTesting = true

        let testBase = ASRService.sanitizeBase(
            ASRService.normalizedBase(baseURL) ?? ASRService.defaultBaseURL
        ).base
        let healthURL = ASRService.makeHealthURL(from: testBase)

        testTask = Task {
            do {
                let (_, model) = try await ASRService.checkHealth(at: healthURL)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isTesting = false
                    connectionTestIsError = false
                    connectionTestMessage = "转写服务连接正常，模型 \(model) 可用"
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isTesting = false
                    connectionTestIsError = true
                    connectionTestMessage = "连接失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func normalized(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct DiarizationConfigurationView: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: () -> Void

    @State private var baseURL = SharedDefaults.shared.diarizationBaseURLOverride ?? ""
    @State private var savedDraft: String? = SharedDefaults.shared.diarizationBaseURLOverride
    @State private var errorMessage: String?
    @State private var showDiscardChangesDialog = false
    @State private var isTesting = false
    @State private var connectionTestMessage: String?
    @State private var connectionTestIsError = false
    @State private var testTask: Task<Void, Never>?

    private var hasUnsavedChanges: Bool {
        normalized(baseURL) != savedDraft
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前来源：\(DiarizationService.endpointSource.summary)")
                        .font(.subheadline.weight(.medium))
                    Text("填写说话人识别服务的 base 地址（如 http://127.0.0.1:19528）。App 会自动拼出识别与健康检查地址。留空保存即恢复默认地址。模拟器可直连本机；真机需填可达的局域网/Tailscale 地址，公网需 HTTPS。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                VStack(spacing: 12) {
                    SettingsTextField(
                        title: "服务地址",
                        text: $baseURL,
                        placeholder: DiarizationService.defaultBaseURLString,
                        identifier: "DiarizationEndpointField"
                    )
                }
                .padding(16)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                if let errorMessage {
                    SettingsMessageCard(text: errorMessage, color: .red, systemImage: "exclamationmark.triangle.fill")
                }

                Button {
                    testDiarizationConnection()
                } label: {
                    HStack(spacing: 6) {
                        if isTesting {
                            ProgressView().scaleEffect(0.8)
                        }
                        Text(isTesting ? "检测中…" : "检测连接")
                        Spacer()
                    }
                }
                .disabled(isTesting)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.indigo)
                .accessibilityIdentifier("DiarizationCheckHealthButton")

                if let connectionTestMessage {
                    SettingsMessageCard(
                        text: connectionTestMessage,
                        color: connectionTestIsError ? .red : .green,
                        systemImage: connectionTestIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        identifier: connectionTestIsError ? "DiarizationConnectionFailureCard" : "DiarizationConnectionSuccessCard"
                    )
                }

                Button("清空为默认地址") {
                    baseURL = ""
                    errorMessage = nil
                    connectionTestMessage = nil
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.indigo)
            }
            .padding(16)
        }
        .navigationTitle("识别服务地址")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("返回") {
                    handleDismiss()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") {
                    save()
                }
                .accessibilityIdentifier("DiarizationConfigSaveButton")
            }
        }
        .confirmationDialog("放弃未保存的修改？", isPresented: $showDiscardChangesDialog, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) {
                dismiss()
            }
            Button("继续编辑", role: .cancel) {}
        }
        .onChange(of: baseURL) { _, _ in errorMessage = nil; connectionTestMessage = nil }
        .onAppear {
            let current = SharedDefaults.shared.diarizationBaseURLOverride
            baseURL = current ?? ""
            savedDraft = current
            connectionTestMessage = nil
            errorMessage = nil
        }
        .onDisappear { testTask?.cancel() }
    }

    private func handleDismiss() {
        if hasUnsavedChanges {
            showDiscardChangesDialog = true
        } else {
            dismiss()
        }
    }

    private func save() {
        connectionTestMessage = nil
        let trimmed = normalized(baseURL)
        if let trimmed {
            // Validate format through the same normalize entry the runtime uses.
            guard (try? DiarizationService.normalizedBaseURL(from: trimmed)) != nil else {
                errorMessage = "服务地址格式无效，请填写完整的 http:// 或 https:// 地址"
                return
            }
        }
        SharedDefaults.shared.diarizationBaseURLOverride = trimmed
        let confirmed = SharedDefaults.shared.diarizationBaseURLOverride
        baseURL = confirmed ?? ""
        savedDraft = confirmed
        onSave()
        dismiss()
    }

    private func testDiarizationConnection() {
        testTask?.cancel()
        connectionTestMessage = nil
        errorMessage = nil

        if let trimmed = normalized(baseURL),
           (try? DiarizationService.normalizedBaseURL(from: trimmed)) == nil {
            errorMessage = "服务地址格式无效，请填写完整的 http:// 或 https:// 地址"
            return
        }

        // Persist the candidate so checkHealth() reads it (then restore on failure-free path).
        let previous = SharedDefaults.shared.diarizationBaseURLOverride
        SharedDefaults.shared.diarizationBaseURLOverride = normalized(baseURL)
        isTesting = true

        testTask = Task {
            defer { SharedDefaults.shared.diarizationBaseURLOverride = previous }
            do {
                let health = try await DiarizationService.checkHealth()
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isTesting = false
                    connectionTestIsError = false
                    let modelInfo = health.model_loaded == true ? "模型已加载" : "模型未加载"
                    connectionTestMessage = "识别服务连接正常，\(modelInfo)"
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isTesting = false
                    connectionTestIsError = true
                    connectionTestMessage = "连接失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func normalized(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct WebDAVConfigurationView: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: () -> Void

    @State private var baseURL = WebDAVConfigurationStore.shared.load().baseURL
    @State private var username = WebDAVConfigurationStore.shared.load().username
    @State private var password = ""
    @State private var savedConfiguration = WebDAVConfigurationStore.shared.load()
    @State private var infoMessage = "保存配置只更新本机账号信息；上传、删除传播与恢复都需要你后续手动触发或等待前台补传。"
    @State private var infoColor: Color = .blue
    @State private var infoIcon = "info.circle.fill"
    @State private var isTestingConnection = false
    @State private var showDiscardChangesDialog = false

    private var latestSyncState: WebDAVSyncState {
        WebDAVSyncStateStore.shared.load()
    }

    private var hasUnsavedChanges: Bool {
        WebDAVConfiguration(
            baseURL: WebDAVConfigurationStore.normalizedValue(baseURL),
            username: WebDAVConfigurationStore.normalizedValue(username),
            hasPassword: !WebDAVConfigurationStore.normalizedValue(password).isEmpty || savedConfiguration.hasPassword
        ) != savedConfiguration || !WebDAVConfigurationStore.normalizedValue(password).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("保存后会用于单设备 WebDAV 云完成。")
                        .font(.subheadline.weight(.medium))
                    Text("v2 会持久化待上传/待删除任务，支持会议音频上传和手动恢复到本机；仍不处理多设备合并。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                VStack(spacing: 12) {
                    SettingsTextField(
                        title: "服务地址",
                        text: $baseURL,
                        placeholder: "https://dav.example.com/voice2text",
                        identifier: "WebDAVBaseURLField"
                    )
                    SettingsTextField(
                        title: "用户名",
                        text: $username,
                        placeholder: "请输入 WebDAV 用户名",
                        identifier: "WebDAVUsernameField"
                    )
                    SettingsSecureField(
                        title: "密码",
                        text: $password,
                        placeholder: savedConfiguration.hasPassword ? "已保存密码；留空则保持不变" : "请输入 WebDAV 密码",
                        identifier: "WebDAVPasswordField"
                    )

                    Text("远程目录会按模块分类创建，涵盖输入记录、会议元数据、会议音频和语音备忘。密码仅保存在本机 Keychain。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14))

                SettingsMessageCard(
                    text: infoMessage,
                    color: infoColor,
                    systemImage: infoIcon,
                    identifier: "WebDAVConfigurationStatusCard"
                )

                SettingsMessageCard(
                    text: syncSummaryMessage ?? "同步范围：输入记录、会议元数据、会议音频、语音备忘。恢复采用合并方式：本机独有记录保留，云端独有记录追加，不做内容覆盖。",
                    color: latestSyncState.status == .failure ? .red : .green,
                    systemImage: latestSyncState.status == .failure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                    identifier: "WebDAVConfigurationSyncSummaryCard"
                )

                Button {
                    testConnection()
                } label: {
                    HStack {
                        Text(isTestingConnection ? "检查中..." : "检查连接")
                        Spacer()
                    }
                }
                .disabled(isTestingConnection)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.blue)
                .accessibilityIdentifier("WebDAVCheckConnectionButton")
            }
            .padding(16)
        }
        .navigationTitle("WebDAV 配置")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("返回") {
                    handleDismiss()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") {
                    save()
                }
                .accessibilityIdentifier("WebDAVSaveButton")
            }
        }
        .confirmationDialog("放弃未保存的修改？", isPresented: $showDiscardChangesDialog, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) {
                dismiss()
            }
            Button("继续编辑", role: .cancel) {}
        }
        .onChange(of: baseURL) { _, _ in resetInfoMessage() }
        .onChange(of: username) { _, _ in resetInfoMessage() }
        .onChange(of: password) { _, _ in resetInfoMessage() }
    }

    private var syncSummaryMessage: String? {
        switch latestSyncState.status {
        case .success:
            if let date = latestSyncState.lastSuccessfulSyncAt {
                return "最近一次上传成功：\(SettingsView.settingsTimestampFormatter.string(from: date))"
            }
            if let date = latestSyncState.lastRestoreAt {
                return "最近一次合并成功：\(SettingsView.settingsTimestampFormatter.string(from: date))"
            }
            return "最近一次操作成功"
        case .failure:
            return latestSyncState.lastErrorSummary
        case .pendingInitialSync:
            return "配置已保存，但尚未把现有本机数据完整上传；可返回设置页点击“立即上传同步”。"
        case .syncing:
            return latestSyncState.currentOperation == .restore
                ? "正在从 WebDAV 下载并合并到本机记录。"
                : "正在处理待上传与待删除队列。"
        case .unconfigured:
            return nil
        }
    }

    private func handleDismiss() {
        if hasUnsavedChanges {
            showDiscardChangesDialog = true
        } else {
            dismiss()
        }
    }

    private func save() {
        do {
            try WebDAVConfigurationStore.shared.save(
                baseURL: baseURL,
                username: username,
                password: password
            )
            savedConfiguration = WebDAVConfigurationStore.shared.load()
            password = ""
            infoMessage = "WebDAV 配置已保存。保存本身不会上传、删除或恢复数据。"
            infoColor = .green
            infoIcon = "checkmark.circle.fill"
            onSave()
        } catch {
            infoMessage = error.localizedDescription
            infoColor = .red
            infoIcon = "exclamationmark.triangle.fill"
        }
    }

    private func testConnection() {
        isTestingConnection = true
        Task {
            defer {
                Task { @MainActor in
                    isTestingConnection = false
                }
            }
            do {
                let resolved = try WebDAVConfigurationStore.shared.resolvedConfiguration(
                    baseURL: baseURL,
                    username: username,
                    password: password
                )
                try await WebDAVSyncCoordinator.shared.testConnection(using: resolved)
                await MainActor.run {
                    infoMessage = "连接成功。此操作只验证地址和账号密码，不会上传、删除或恢复任何本机数据。"
                    infoColor = .green
                    infoIcon = "checkmark.circle.fill"
                }
            } catch {
                await MainActor.run {
                    infoMessage = error.localizedDescription
                    infoColor = .red
                    infoIcon = "exclamationmark.triangle.fill"
                }
            }
        }
    }

    private func resetInfoMessage() {
        infoMessage = "保存配置只更新本机账号信息；上传、删除传播与恢复都需要你后续手动触发或等待前台补传。"
        infoColor = .blue
        infoIcon = "info.circle.fill"
    }
}

private struct SettingsTextField: View {
    let title: String
    @Binding var text: String
    let placeholder: String
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier(identifier)
        }
    }
}

private struct SettingsSecureField: View {
    let title: String
    @Binding var text: String
    let placeholder: String
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            SecureField(placeholder, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier(identifier)
        }
    }
}

private struct SettingsMessageCard: View {
    let text: String
    let color: Color
    let systemImage: String
    var identifier: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
            Text(text)
                .font(.footnote)
            Spacer()
        }
        .padding(12)
        .background(color.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier(identifier ?? "")
    }
}

private struct RefineTemplateEditor: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let insertPlaceholderTrigger: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> EditorContainerView {
        let view = EditorContainerView()
        view.textView.delegate = context.coordinator
        view.textView.text = text
        view.placeholderLabel.text = placeholder
        view.placeholderLabel.isHidden = !text.isEmpty
        return view
    }

    func updateUIView(_ uiView: EditorContainerView, context: Context) {
        context.coordinator.parent = self
        if uiView.textView.text != text {
            uiView.textView.text = text
        }
        uiView.placeholderLabel.isHidden = !text.isEmpty
        uiView.textView.accessibilityValue = text.isEmpty ? placeholder : text

        if insertPlaceholderTrigger != context.coordinator.lastInsertTrigger {
            context.coordinator.lastInsertTrigger = insertPlaceholderTrigger
            let selectedRange = uiView.textView.selectedRange
            let nsText = uiView.textView.text as NSString? ?? ""
            let replacement = RefineTemplateConfig.placeholder
            let updatedText = nsText.replacingCharacters(in: selectedRange, with: replacement)
            uiView.textView.text = updatedText
            uiView.textView.selectedRange = NSRange(location: selectedRange.location + replacement.count, length: 0)
            context.coordinator.textViewDidChange(uiView.textView)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: RefineTemplateEditor
        var lastInsertTrigger = 0

        init(parent: RefineTemplateEditor) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            if let container = textView.superview as? EditorContainerView {
                container.placeholderLabel.isHidden = !textView.text.isEmpty
            }
        }
    }
}

private final class EditorContainerView: UIView {
    let textView = UITextView()
    let placeholderLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.secondarySystemBackground

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .clear
        textView.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        textView.textContainerInset = UIEdgeInsets(top: 14, left: 10, bottom: 14, right: 10)
        textView.autocorrectionType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.autocapitalizationType = .none
        textView.accessibilityLabel = "AI 润色模板编辑区"
        textView.accessibilityHint = "模板必须包含 {{TRANSCRIPT}} 占位符"

        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.numberOfLines = 0
        placeholderLabel.isAccessibilityElement = false

        addSubview(textView)
        addSubview(placeholderLabel)

        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: topAnchor),
            textView.leadingAnchor.constraint(equalTo: leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholderLabel.topAnchor.constraint(equalTo: topAnchor, constant: 22),
            placeholderLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private extension View {
    func cardStyle() -> some View {
        padding(16)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

#Preview {
    SettingsView()
        .environment(AppState())
}
