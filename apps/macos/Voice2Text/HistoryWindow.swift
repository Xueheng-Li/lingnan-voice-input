import SwiftUI
import AppKit

// MARK: - SwiftUI View

struct HistoryView: View {
    @State private var items: [HistoryItem] = TranscriptionHistory.shared.items
    @State private var copiedID: UUID? = nil
    @State private var searchText = ""

    private var filtered: [HistoryItem] {
        if searchText.isEmpty { return items }
        return items.filter { $0.text.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索历史记录...", text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text("\(items.count) 条")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("清空") {
                    TranscriptionHistory.shared.clear()
                }
                .foregroundStyle(.red)
                .buttonStyle(.plain)
                .font(.caption)
                .disabled(items.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)

            Divider()

            if filtered.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.largeTitle)
                        .foregroundStyle(.tertiary)
                    Text(items.isEmpty ? "暂无历史记录" : "无匹配结果")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(filtered) { item in
                        HistoryRowView(item: item, copiedID: $copiedID) {
                            TranscriptionHistory.shared.remove(id: item.id)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .onAppear {
            TranscriptionHistory.shared.onChanged = {
                DispatchQueue.main.async {
                    self.items = TranscriptionHistory.shared.items
                }
            }
        }
        .onDisappear {
            TranscriptionHistory.shared.onChanged = nil
        }
    }
}

struct HistoryRowView: View {
    let item: HistoryItem
    @Binding var copiedID: UUID?
    let onDelete: () -> Void

    private var isCopied: Bool { copiedID == item.id }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.text)
                        .font(.body)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        Text(Self.timeFormatter.string(from: item.timestamp))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        if item.isPolished {
                            Label("AI润色", systemImage: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(.purple)
                                .labelStyle(.titleAndIcon)
                        }
                    }
                }
                Spacer()
                HStack(spacing: 8) {
                    Button {
                        copyToClipboard(item.text)
                    } label: {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(isCopied ? .green : .secondary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("复制文本")

                    Button {
                        onDelete()
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("删除此条")
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            copyToClipboard(item.text)
        }
        .contextMenu {
            Button("复制") { copyToClipboard(item.text) }
            Button("删除", role: .destructive) { onDelete() }
        }
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedID = item.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedID == item.id { copiedID = nil }
        }
    }
}
