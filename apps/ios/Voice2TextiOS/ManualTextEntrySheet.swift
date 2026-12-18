import SwiftUI

enum ManualEntryTarget {
    case meeting
    case voiceMemo

    var navigationTitle: String {
        switch self {
        case .meeting: return "添加会议文本"
        case .voiceMemo: return "添加备忘文本"
        }
    }
    var contentPlaceholder: String {
        switch self {
        case .meeting: return "粘贴或输入会议记录内容..."
        case .voiceMemo: return "粘贴或输入备忘内容..."
        }
    }
    var titlePlaceholder: String {
        switch self {
        case .meeting: return "会议标题（选填）"
        case .voiceMemo: return "备忘标题（选填）"
        }
    }
    var defaultTitle: String {
        switch self {
        case .meeting: return "手动添加"
        case .voiceMemo: return "手动备忘"
        }
    }
}

struct ManualTextEntrySheet: View {
    let target: ManualEntryTarget
    @Binding var isPresented: Bool
    var onSave: (String, String) -> Void  // (title, content)

    @State private var title = ""
    @State private var content = ""
    @State private var isSaving = false
    @State private var showDiscardAlert = false
    @FocusState private var focusedField: Field?

    private enum Field { case title, content }

    private var contentTrimmed: String { content.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !contentTrimmed.isEmpty && !isSaving }
    private var hasContent: Bool { !contentTrimmed.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(target.titlePlaceholder, text: $title)
                        .focused($focusedField, equals: .title)
                        .accessibilityIdentifier("ManualEntryTitleField")
                }

                Section {
                    ZStack(alignment: .topLeading) {
                        if content.isEmpty {
                            Text(target.contentPlaceholder)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                        }
                        TextEditor(text: $content)
                            .focused($focusedField, equals: .content)
                            .frame(minHeight: 200)
                            .accessibilityIdentifier("ManualEntryContentEditor")
                    }
                } footer: {
                    HStack {
                        Text("保存后可在详情页触发 AI 整理")
                        Spacer()
                        Text("\(content.count) 字")
                            .foregroundStyle(content.count > 50000 ? .orange : .secondary)
                    }
                    .font(.caption)
                }
            }
            .navigationTitle(target.navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled(hasContent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if hasContent {
                            showDiscardAlert = true
                        } else {
                            isPresented = false
                        }
                    }
                    .disabled(isSaving)
                    .accessibilityIdentifier("ManualEntryCloseButton")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("保存") { save() }
                            .bold()
                            .disabled(!canSave)
                            .accessibilityIdentifier("ManualEntrySaveButton")
                    }
                }
            }
            .alert("放弃编辑？", isPresented: $showDiscardAlert) {
                Button("继续编辑", role: .cancel) { }
                Button("放弃", role: .destructive) { isPresented = false }
            } message: {
                Text("已输入的内容将不会保存")
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    focusedField = .content
                }
            }
        }
    }

    private func save() {
        guard canSave else { return }
        isSaving = true
        let finalTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        onSave(finalTitle, contentTrimmed)
        isPresented = false
    }
}
