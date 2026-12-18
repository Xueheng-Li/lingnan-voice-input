import SwiftUI

struct VoiceMemoRecordView: View {
    @State private var memos: [VoiceMemo] = []
    @State private var searchText = ""
    @State private var navigationPath = NavigationPath()
    @State private var showRecordingSheet = false
    @State private var showManualEntrySheet = false
    @State private var savedMemoToOpenID: UUID?
    @State private var orphanToHandle: VoiceMemo?
    @Environment(\.editMode) private var editMode

    private var filteredMemos: [VoiceMemo] {
        if searchText.isEmpty { return memos }
        return memos.filter {
            $0.title.localizedCaseInsensitiveContains(searchText) ||
            $0.rawTranscript.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if memos.isEmpty {
                    emptyStateView
                } else {
                    List {
                        ForEach(filteredMemos) { memo in
                            if memo.isOrphan {
                                Button {
                                    orphanToHandle = memo
                                } label: {
                                    memoRow(memo)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("MemoRow_\(memo.id.uuidString.prefix(8))")
                            } else {
                                NavigationLink(value: memo) {
                                    memoRow(memo)
                                }
                                .accessibilityIdentifier("MemoRow_\(memo.id.uuidString.prefix(8))")
                            }
                        }
                        .onDelete(perform: deleteMemos)

                        Section {
                            HStack {
                                Text("存储占用")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(VoiceMemoStorage.shared.totalStorageFormatted())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .searchable(text: $searchText, prompt: "搜索备忘录")
                    .accessibilityIdentifier("MemoSearchField")
                }
            }
            .overlay(alignment: .bottomLeading) { textFABOverlay }
            .overlay(alignment: .bottomTrailing) { voiceFABOverlay }
            .navigationTitle("语音备忘")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: VoiceMemo.self) { memo in
                VoiceMemoDetailView(memoId: memo.id)
            }
            .onAppear { loadMemos() }
            .onReceive(NotificationCenter.default.publisher(for: .webDAVLocalDataDidChange)) { _ in
                loadMemos()
            }
            .onReceive(NotificationCenter.default.publisher(for: .voiceMemoDidUpdate)) { _ in
                loadMemos()
            }
            .refreshable { loadMemos() }
            .fullScreenCover(isPresented: $showRecordingSheet) {
                VoiceMemoRecordingSheet(isPresented: $showRecordingSheet, autoStart: true) { memo in
                    savedMemoToOpenID = memo.id
                }
            }
            .onChange(of: showRecordingSheet) { _, isShowing in
                if !isShowing {
                    loadMemos()
                    openSavedMemoIfNeeded()
                }
            }
            .onChange(of: memos) { _, _ in
                openSavedMemoIfNeeded()
            }
            .sheet(isPresented: $showManualEntrySheet) {
                ManualTextEntrySheet(target: .voiceMemo, isPresented: $showManualEntrySheet) { title, text in
                    let memo = VoiceMemo(rawTranscript: text, title: title.isEmpty ? ManualEntryTarget.voiceMemo.defaultTitle : title)
                    try? VoiceMemoStorage.shared.saveMemo(memo)
                    savedMemoToOpenID = memo.id
                }
            }
            .onChange(of: showManualEntrySheet) { _, isShowing in
                if !isShowing {
                    loadMemos()
                    openSavedMemoIfNeeded()
                }
            }
            .confirmationDialog(
                "空白录音",
                isPresented: Binding(
                    get: { orphanToHandle != nil },
                    set: { if !$0 { orphanToHandle = nil } }
                ),
                titleVisibility: .visible,
                presenting: orphanToHandle
            ) { memo in
                Button("删除", role: .destructive) {
                    try? VoiceMemoStorage.shared.deleteMemo(memo)
                    orphanToHandle = nil
                    loadMemos()
                }
                Button("保留", role: .cancel) {
                    orphanToHandle = nil
                }
            } message: { _ in
                Text("此条录音没有文字也没有可用音频，是否删除？")
            }
        }
    }

    // MARK: - FAB Overlays

    @ViewBuilder
    private var textFABOverlay: some View {
        if editMode?.wrappedValue != .active {
            textFAB(identifier: "MemoTextFAB", label: "手动新建备忘") {
                guard !showRecordingSheet else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showManualEntrySheet = true
            }
            .padding(.leading, 20)
            .padding(.bottom, 20)
        }
    }

    @ViewBuilder
    private var voiceFABOverlay: some View {
        if editMode?.wrappedValue != .active {
            voiceFAB(systemImage: "mic.badge.plus", identifier: "MemoVoiceFAB", label: "录音新建备忘") {
                guard !showManualEntrySheet else { return }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                showRecordingSheet = true
            }
            .padding(.trailing, 20)
            .padding(.bottom, 20)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "note.text")
                .font(.system(size: 60))
                .foregroundStyle(.tertiary)
            Text("暂无语音备忘")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("右下角语音录入，左下角文字录入")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
        }
        .accessibilityIdentifier("MemoEmptyState")
    }

    private func memoRow(_ memo: VoiceMemo) -> some View {
        let isOrphan = memo.isOrphan
        let isFailed = !isOrphan && memo.status == .failed
        // R7 Flag A: a Watch memo whose deferred AI is still running is NOT a draft.
        let isInProgress = !isOrphan && !isFailed && memo.isWatchInProgress
        let isDraft = !isOrphan && !isFailed && !isInProgress && memo.isUIDraft

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                if isOrphan {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .accessibilityHidden(true)
                } else if isFailed {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                        .accessibilityHidden(true)
                }
                Text(memo.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if isInProgress {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.trianglehead.2.clockwise")
                        Text("AI 整理中…")
                    }
                    .font(.caption2.bold())
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.blue.opacity(0.12), in: Capsule())
                    .accessibilityLabel("AI 整理中")
                } else if isDraft {
                    Text("未审")
                        .font(.caption2.bold())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                        .accessibilityLabel("草稿，未完成")
                }
                if memo.organizedContent != nil && !isOrphan && !isFailed {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.purple)
                        .font(.caption)
                }
            }

            HStack {
                Label(memo.dateFormatted, systemImage: "calendar")
                if !isOrphan {
                    Spacer()
                    Label("\(memo.wordCount)字", systemImage: "doc.text")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if isOrphan {
                Label("未保存音频", systemImage: "waveform.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if isFailed {
                Label("处理失败", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red.opacity(0.8))
            } else if isInProgress {
                Label(memo.preview.isEmpty ? "等待转写与 AI 整理…" : "AI 整理中…",
                      systemImage: "sparkles")
                    .font(.caption)
                    .foregroundStyle(.blue.opacity(0.85))
            } else if !memo.preview.isEmpty {
                Text(memo.preview)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .opacity(isOrphan ? 0.55 : (isFailed ? 0.85 : 1.0))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(for: memo,
                                               isOrphan: isOrphan,
                                               isDraft: isDraft,
                                               isFailed: isFailed,
                                               isInProgress: isInProgress))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(accessibilityHint(isOrphan: isOrphan, isFailed: isFailed))
    }

    private func accessibilityHint(isOrphan: Bool, isFailed: Bool) -> String {
        if isOrphan { return "双击查看选项" }
        if isFailed { return "双击查看详情" }
        return "双击查看详情"
    }

    private func accessibilityLabel(for memo: VoiceMemo,
                                    isOrphan: Bool,
                                    isDraft: Bool,
                                    isFailed: Bool,
                                    isInProgress: Bool) -> String {
        var parts: [String] = []
        if isOrphan          { parts.append("空白录音，未保存音频") }
        else if isFailed     { parts.append("处理失败") }
        else if isInProgress { parts.append("AI 整理中") }
        else if isDraft      { parts.append("草稿，未完成") }
        parts.append(memo.title)
        parts.append(memo.dateFormatted)
        if !isOrphan { parts.append("\(memo.wordCount) 字") }
        return parts.joined(separator: "，")
    }

    private func loadMemos() {
        memos = VoiceMemoStorage.shared.loadAllMemos()
    }

    private func deleteMemos(at offsets: IndexSet) {
        for index in offsets {
            let memo = filteredMemos[index]
            try? VoiceMemoStorage.shared.deleteMemo(memo)
        }
        loadMemos()
    }

    private func openSavedMemoIfNeeded() {
        guard !showRecordingSheet, !showManualEntrySheet, let savedMemoToOpenID else { return }
        guard let memo = memos.first(where: { $0.id == savedMemoToOpenID }) else { return }
        self.savedMemoToOpenID = nil
        navigationPath.append(memo)
    }

    // MARK: - FAB Helpers

    private func voiceFAB(systemImage: String,
                          identifier: String,
                          label: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(Circle().fill(.orange))
                .shadow(color: .orange.opacity(0.4), radius: 16, x: 0, y: 8)
        }
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(label)
    }

    private func textFAB(identifier: String,
                         label: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 64, height: 64)
                .background(
                    Circle()
                        .fill(Color(.secondarySystemBackground))
                        .overlay(Circle().stroke(.orange.opacity(0.45), lineWidth: 1))
                )
                .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 4)
        }
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(label)
    }
}
