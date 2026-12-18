import SwiftUI

struct SimpleMarkdownView: View {
    let content: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(content.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                renderLine(line)
            }
        }
        .accessibilityIdentifier("MarkdownContent")
    }

    @ViewBuilder
    private func renderLine(_ line: String) -> some View {
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        if trimmed.hasPrefix("## ") {
            let headerText = String(trimmed.dropFirst(3))
            Text(headerText)
                .font(.body)
                .bold()
                .foregroundStyle(.purple)
                .padding(.top, 8)

        } else if trimmed.hasPrefix("- [x]") || trimmed.hasPrefix("- [X]") {
            let itemText = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "checkmark.square.fill")
                    .foregroundStyle(.purple)
                    .font(.body)
                inlineMarkdownText(itemText)
                    .strikethrough()
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 4)

        } else if trimmed.hasPrefix("- [ ]") {
            let itemText = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "square")
                    .foregroundStyle(.secondary)
                    .font(.body)
                inlineMarkdownText(itemText)
            }
            .padding(.leading, 4)

        } else if trimmed.hasPrefix("- ") {
            let itemText = String(trimmed.dropFirst(2))
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 5))
                    .foregroundStyle(.secondary)
                    .padding(.top, 7)
                inlineMarkdownText(itemText)
            }
            .padding(.leading, 4)

        } else if trimmed.isEmpty {
            Spacer().frame(height: 2)

        } else {
            inlineMarkdownText(trimmed)
        }
    }

    @ViewBuilder
    private func inlineMarkdownText(_ text: String) -> some View {
        if let attributed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            Text(attributed)
                .font(.body)
        } else {
            Text(text)
                .font(.body)
        }
    }
}

#Preview {
    ScrollView {
        SimpleMarkdownView(content: """
        ## 摘要
        用1-2句话概括备忘内容

        ## 要点
        - 提取的要点1
        - **重要**的要点2
        - *斜体*文字测试

        ## 待办事项
        - [ ] 提取的待办1
        - [x] 已完成的待办2
        - [ ] 另一个待办

        普通文本行，支持 **加粗** 和 *斜体*。
        """)
        .padding()
    }
}
