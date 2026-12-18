import SwiftUI

struct ExportSheet: View {
    let content: any ExportableContent
    @Environment(\.dismiss) private var dismiss

    @State private var includeSummary: Bool
    @State private var includeTranscript: Bool
    @State private var includeAudio: Bool = false
    @State private var format: ExportFormat = .plainText
    @State private var isGenerating = false
    @State private var exportURLs: [URL] = []
    @State private var showShareSheet = false
    @State private var showError = false
    @State private var errorMessage = ""

    init(content: any ExportableContent) {
        self.content = content
        _includeSummary = State(initialValue: content.summaryMarkdown != nil)
        _includeTranscript = State(initialValue: content.transcriptPlain != nil)
    }

    private var selectedCount: Int {
        var count = 0
        if includeSummary { count += 1 }
        if includeTranscript { count += 1 }
        if includeAudio { count += 1 }
        return count
    }

    var body: some View {
        NavigationStack {
            Form {
                // Section 1: Content selection
                Section("导出内容") {
                    if content.summaryMarkdown != nil {
                        Toggle(isOn: $includeSummary) {
                            Label(content.summaryLabel, systemImage: "sparkles")
                                .symbolRenderingMode(.hierarchical)
                        }
                    }
                    if content.transcriptPlain != nil {
                        Toggle(isOn: $includeTranscript) {
                            Label(content.transcriptLabel, systemImage: "text.alignleft")
                                .symbolRenderingMode(.hierarchical)
                        }
                    }
                    if content.audioFileURL != nil {
                        Toggle(isOn: $includeAudio) {
                            Label("语音文件", systemImage: "waveform")
                                .symbolRenderingMode(.hierarchical)
                        }
                    }
                }

                // Section 2: Format picker (only when text content selected)
                if includeSummary || includeTranscript {
                    Section("导出格式") {
                        Picker("格式", selection: $format) {
                            ForEach(ExportFormat.allCases) { f in
                                Text(f.label).tag(f)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                // Section 3: Share button
                Section {
                    Button {
                        generateAndShare()
                    } label: {
                        HStack {
                            Spacer()
                            if isGenerating {
                                ProgressView().controlSize(.small)
                                Text("准备中...")
                            } else {
                                Label("分享 (\(selectedCount) 个文件)", systemImage: "square.and.arrow.up")
                            }
                            Spacer()
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(selectedCount == 0 || isGenerating)
                    .accessibilityIdentifier("ExportShareButton")
                }
                .listRowBackground(Color.clear)
            }
            .navigationTitle("导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .presentationDetents([.medium])
            .sheet(isPresented: $showShareSheet) {
                ExportActivityView(activityItems: exportURLs) {
                    showShareSheet = false
                    dismiss()
                }
            }
            .alert("导出失败", isPresented: $showError) {
                Button("好的", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
        }
        .onDisappear {
            DocumentExporter.cleanExportDirectory()
        }
    }

    private func generateAndShare() {
        isGenerating = true
        Task {
            do {
                DocumentExporter.cleanExportDirectory()
                var urls: [URL] = []
                let title = content.exportTitle
                let date = content.exportDate

                if includeSummary, let md = content.summaryMarkdown {
                    if format == .image {
                        let url = try await DocumentExporter.exportScreenshot(
                            title: title, date: date, content: md, contentLabel: "summary"
                        )
                        urls.append(url)
                    } else {
                        let url = try DocumentExporter.exportFile(
                            title: title, date: date, content: md,
                            contentLabel: "summary", format: format
                        )
                        urls.append(url)
                    }
                }

                if includeTranscript, let transcript = content.transcriptPlain {
                    if format == .image {
                        let url = try await DocumentExporter.exportScreenshot(
                            title: title, date: date, content: transcript, contentLabel: "transcript"
                        )
                        urls.append(url)
                    } else {
                        let url = try DocumentExporter.exportFile(
                            title: title, date: date, content: transcript,
                            contentLabel: "transcript", format: format
                        )
                        urls.append(url)
                    }
                }

                if includeAudio, let audioURL = content.audioFileURL {
                    urls.append(audioURL)
                }

                await MainActor.run {
                    exportURLs = urls
                    isGenerating = false
                    if !urls.isEmpty {
                        showShareSheet = true
                    }
                }
            } catch {
                await MainActor.run {
                    isGenerating = false
                    errorMessage = error.localizedDescription
                    showError = true
                }
            }
        }
    }
}

// MARK: - Export Activity View

struct ExportActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
