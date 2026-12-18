import CryptoKit
import Foundation
import Observation
import SwiftUI
import UIKit

// MARK: - UI Constants & Styles

private enum TodoUI {
    // -- Spacing --
    static let sectionSpacing: CGFloat = 20
    static let itemSpacing: CGFloat = 6
    static let gridSpacing: CGFloat = 12
    static let horizontalPadding: CGFloat = 16
    static let cardPadding: CGFloat = 14
    static let rowVerticalPadding: CGFloat = 8
    // -- Radius --
    static let cardRadius: CGFloat = 16
    static let bannerRadius: CGFloat = 12
    static let chipRadius: CGFloat = 6
    static let iconBubbleRadius: CGFloat = 10
    // -- Sizes --
    static let smartListMinHeight: CGFloat = 88
    static let checkboxSize: CGFloat = 22
    static let iconBubbleSize: CGFloat = 32
    static let metaSpacing: CGFloat = 6
    static let fabSize: CGFloat = 72
    static let fabIconSize: CGFloat = 30
    // -- Colors --
    static let background = Color(.systemBackground)
    static let cardBackground = Color(.secondarySystemGroupedBackground)
}

private struct SmartListCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: configuration.isPressed)
    }
}

private enum TodoHaptic {
    static func completed() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    static func uncompleted() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    static func deleted() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
    static func imported() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    static func tap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

// MARK: - Undo

private enum TodoUndoAction {
    case completed(TodoRecord)
    case deleted(TodoRecord)
    case dismissed(TodoRecommendation)

    var message: String {
        switch self {
        case .completed: return "已标记完成"
        case .deleted: return "已删除"
        case .dismissed: return "已跳过推荐"
        }
    }
}

@Observable
@MainActor
private final class TodoUndoState {
    var action: TodoUndoAction?
    var showToast = false
    private var dismissTask: Task<Void, Never>?

    func trigger(_ action: TodoUndoAction) {
        dismissTask?.cancel()
        self.action = action
        withAnimation(.spring(response: 0.3)) {
            showToast = true
        }
        dismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                self.showToast = false
            }
        }
    }

    func performUndo(store: TodoStore) {
        dismissTask?.cancel()
        guard let action else { return }
        withAnimation(.spring(response: 0.3)) {
            showToast = false
        }
        switch action {
        case .completed(let original):
            store.restoreTodo(original)
            TodoHaptic.uncompleted()
        case .deleted(let todo):
            store.restoreTodo(todo)
            TodoHaptic.tap()
        case .dismissed(let recommendation):
            store.restoreRecommendation(recommendation)
            TodoHaptic.tap()
        }
    }

    func cancelPending() {
        dismissTask?.cancel()
    }
}

// MARK: - Navigation

private enum TodoRoute: Hashable {
    case inbox
    case smartList(TodoSmartList)
    case meeting(UUID)
    case voiceMemo(UUID)
    case thoughtDiaryTimeline
}

// MARK: - TodoListView (Home)

struct TodoListView: View {
    @State private var store = TodoStore()
    @State private var path = NavigationPath()
    @State private var showAddSheet = false
    @State private var editingTodo: TodoRecord?
    @State private var undo = TodoUndoState()

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: TodoUI.sectionSpacing) {
                    if let error = store.errorBanner {
                        TodoInlineBanner(text: error)
                    }

                    smartListsGrid
                    recommendationPreviewSection
                    recentTodosSection
                }
                .padding(.horizontal, TodoUI.horizontalPadding)
                .padding(.vertical, TodoUI.rowVerticalPadding)
            }
            .background(TodoUI.background)
            .navigationTitle("待办")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: TodoRoute.inbox) {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                            Text("推荐导入")
                        }
                    }
                    .accessibilityIdentifier("TodoInboxToolbarButton")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Button {
                    showAddSheet = true
                    TodoHaptic.tap()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: TodoUI.fabIconSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: TodoUI.fabSize, height: TodoUI.fabSize)
                        .background(Circle().fill(.orange))
                        .shadow(color: .orange.opacity(0.4), radius: 16, x: 0, y: 8)
                }
                .padding(.trailing, 20)
                .padding(.bottom, 20)
                .accessibilityIdentifier("TodoFAB")
                .accessibilityLabel("添加待办")
            }
            .sheet(isPresented: $showAddSheet) {
                TodoAddSheet(store: store)
            }
            .sheet(item: $editingTodo) { todo in
                TodoEditSheet(store: store, todo: todo)
            }
            .overlay(alignment: .bottom) {
                if undo.showToast, let action = undo.action {
                    TodoUndoToast(
                        message: action.message,
                        onUndo: { undo.performUndo(store: store) }
                    )
                    .padding(.bottom, 96)
                }
            }
            .onDisappear {
                undo.cancelPending()
            }
            .navigationDestination(for: TodoRoute.self) { route in
                switch route {
                case .inbox:
                    TodoRecommendationInboxView(store: store, onOpenSource: openSource)
                case .smartList(let kind):
                    TodoSmartListDetailView(kind: kind, store: store, onOpenSource: openSource)
                case .meeting(let id):
                    MeetingDetailView(meetingId: id)
                case .voiceMemo(let id):
                    VoiceMemoDetailView(memoId: id)
                case .thoughtDiaryTimeline:
                    ThoughtDiaryTimelineView()
                }
            }
            .task {
                guard store.recommendations.isEmpty && store.todos.isEmpty && !store.isLoading else { return }
                store.load()
            }
            .refreshable {
                store.refresh()
            }
        }
        .accessibilityIdentifier("TodoHomeView")
    }

    // MARK: - Smart List Grid

    private var smartListsGrid: some View {
        LazyVGrid(columns: [
            GridItem(.flexible(), spacing: TodoUI.gridSpacing),
            GridItem(.flexible(), spacing: TodoUI.gridSpacing)
        ], spacing: TodoUI.gridSpacing) {
            ForEach(TodoSmartList.allCases) { kind in
                NavigationLink(value: TodoRoute.smartList(kind)) {
                    TodoSmartListCard(kind: kind, count: store.homeSnapshot.count(for: kind))
                }
                .buttonStyle(SmartListCardButtonStyle())
                .accessibilityIdentifier(smartListIdentifier(for: kind))
            }
        }
    }

    // MARK: - Recommendation Preview Section

    private var recommendationPreviewSection: some View {
        VStack(alignment: .leading, spacing: TodoUI.itemSpacing) {
            HStack {
                Label("推荐导入", systemImage: "sparkles")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !store.visibleRecommendations.isEmpty {
                    Text("\(min(store.visibleRecommendations.count, 99))")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(minWidth: 20, minHeight: 20)
                        .background(Circle().fill(.orange))
                }
            }
            .accessibilityIdentifier("TodoRecommendationPreviewSection")

            if store.isLoading && store.homeSnapshot.recommendations.isEmpty {
                TodoLoadingCard(text: "正在整理推荐任务...")
            } else if store.homeSnapshot.recommendations.isEmpty {
                TodoEmptySectionCard(
                    icon: "sparkles.rectangle.stack",
                    title: "暂无推荐任务",
                    message: "会议摘要、语音备忘和思想日记中的下一步\n会自动出现在这里"
                )
                .accessibilityIdentifier("TodoRecommendationEmptyState")
            } else {
                VStack(spacing: TodoUI.itemSpacing) {
                    let items = store.homeSnapshot.recommendations
                    ForEach(items) { recommendation in
                        HStack(spacing: 0) {
                            NavigationLink(value: TodoRoute.inbox) {
                                TodoRecommendationPreviewRow(recommendation: recommendation)
                            }
                            .buttonStyle(.plain)

                            Button {
                                withAnimation(.snappy(duration: 0.3)) {
                                    store.importSingleRecommendation(recommendation.id)
                                }
                                TodoHaptic.imported()
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.blue)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("快速导入")
                        }
                        .accessibilityIdentifier("TodoRecommendationCard_\(recommendation.id.uuidString)")

                        if recommendation.id != items.last?.id {
                            Divider().padding(.leading, 30)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Recent Todos Section

    private var recentTodosSection: some View {
        VStack(alignment: .leading, spacing: TodoUI.itemSpacing) {
            HStack {
                Label("最近添加", systemImage: "tray.full.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                NavigationLink(value: TodoRoute.smartList(.all)) {
                    Text("查看全部")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.blue)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }

            if store.homeSnapshot.recentTodos.isEmpty {
                TodoEmptySectionCard(
                    icon: "checklist",
                    title: "还没有待办事项",
                    message: "从推荐导入里挑选需要执行的任务"
                )
                .accessibilityIdentifier("TodoHomeEmptyState")
            } else {
                VStack(spacing: TodoUI.itemSpacing) {
                    let items = store.homeSnapshot.recentTodos
                    ForEach(items) { todo in
                        TodoRecentRow(
                            todo: todo,
                            onToggle: {
                                let wasCompleted = todo.isCompleted
                                withAnimation(.snappy(duration: 0.3)) {
                                    store.toggleCompleted(todo.id)
                                }
                                if wasCompleted { TodoHaptic.uncompleted() } else { TodoHaptic.completed() }
                            },
                            onOpenSource: {
                                if let source = todo.primarySource {
                                    openSource(source)
                                }
                            },
                            sourceAvailable: todo.primarySource.map(store.sourceStillExists) ?? false
                        )
                        .contextMenu {
                            Button {
                                let wasCompleted = todo.isCompleted
                                let original = todo
                                withAnimation { store.toggleCompleted(todo.id) }
                                if wasCompleted {
                                    TodoHaptic.uncompleted()
                                } else {
                                    TodoHaptic.completed()
                                    undo.trigger(.completed(original))
                                }
                            } label: {
                                Label(
                                    todo.isCompleted ? "取消完成" : "标记为完成",
                                    systemImage: todo.isCompleted ? "arrow.uturn.backward" : "checkmark.circle"
                                )
                            }

                            Button {
                                editingTodo = todo
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }

                            if let source = todo.primarySource, store.sourceStillExists(source) {
                                Button {
                                    openSource(source)
                                } label: {
                                    Label("查看来源", systemImage: "link")
                                }
                            }

                            Divider()

                            Button(role: .destructive) {
                                let original = todo
                                withAnimation(.easeInOut(duration: 0.3)) {
                                    store.deleteTodo(todo.id)
                                }
                                TodoHaptic.deleted()
                                undo.trigger(.deleted(original))
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }

                        if todo.id != items.last?.id {
                            Divider().padding(.leading, 30)
                        }
                    }
                }
            }
        }
        .padding(.bottom, TodoUI.horizontalPadding)
    }

    private func openSource(_ source: TodoSourceReference) {
        switch source.navigationTarget {
        case .meeting(let id):
            path.append(TodoRoute.meeting(id))
        case .voiceMemo(let id):
            path.append(TodoRoute.voiceMemo(id))
        case .thoughtDiaryTimeline:
            path.append(TodoRoute.thoughtDiaryTimeline)
        }
    }

    private func smartListIdentifier(for kind: TodoSmartList) -> String {
        switch kind {
        case .today:
            return "TodoSmartListTodayCard"
        case .scheduled:
            return "TodoSmartListScheduledCard"
        case .all:
            return "TodoSmartListAllCard"
        case .completed:
            return "TodoSmartListCompletedCard"
        }
    }
}

// MARK: - Smart List Card

private struct TodoSmartListCard: View {
    let kind: TodoSmartList
    let count: Int

    private var tint: Color {
        switch kind {
        case .today: return .blue
        case .scheduled: return .orange
        case .all: return Color(uiColor: .systemIndigo)
        case .completed: return .green
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: kind.iconName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: TodoUI.iconBubbleSize, height: TodoUI.iconBubbleSize)
                .background(
                    RoundedRectangle(cornerRadius: TodoUI.iconBubbleRadius, style: .continuous)
                        .fill(tint.gradient)
                )

            Spacer(minLength: 4)

            Text("\(count)")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)
                .contentTransition(.numericText())

            Text(kind.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: TodoUI.smartListMinHeight, alignment: .leading)
        .padding(TodoUI.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: TodoUI.cardRadius, style: .continuous)
                .fill(TodoUI.cardBackground)
        )
    }
}

// MARK: - Recommendation Preview Row

private struct TodoRecommendationPreviewRow: View {
    let recommendation: TodoRecommendation

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(sourceColor.opacity(0.2))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(recommendation.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Text(originLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let date = recommendation.suggestedDate {
                        Text(TodoDateFormatters.shortDate.string(from: date))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(.quaternaryLabel))
        }
        .padding(.vertical, 6)
    }

    private var sourceColor: Color {
        switch recommendation.originKind {
        case .meetingActionItem: return .orange
        case .voiceMemoCheckbox: return .blue
        case .thoughtDiaryMilestone, .thoughtDiaryThread: return .purple
        }
    }

    private var originLabel: String {
        switch recommendation.originKind {
        case .meetingActionItem: return "会议行动项"
        case .voiceMemoCheckbox: return "备忘待办"
        case .thoughtDiaryMilestone, .thoughtDiaryThread: return "思想下一步"
        }
    }
}

// MARK: - Shared Row Components

private struct TodoRecentRow: View {
    let todo: TodoRecord
    let onToggle: () -> Void
    let onOpenSource: () -> Void
    let sourceAvailable: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggle) {
                Image(systemName: todo.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: TodoUI.checkboxSize))
                    .foregroundStyle(todo.isCompleted ? .green : Color(.tertiaryLabel))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
            .accessibilityIdentifier("TodoCompleteToggle_\(todo.id.uuidString)")

            VStack(alignment: .leading, spacing: 4) {
                Text(todo.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(todo.isCompleted ? .secondary : .primary)
                    .strikethrough(todo.isCompleted, color: .secondary)
                    .lineLimit(2)

                HStack(spacing: TodoUI.metaSpacing) {
                    if let deadlineText = todo.deadlineText {
                        Label(deadlineText, systemImage: "calendar")
                    }
                    if let assignee = todo.assignee, !assignee.isEmpty {
                        Label(assignee, systemImage: "person.fill")
                    }
                    if let source = todo.primarySource {
                        TodoSourceChip(
                            source: source,
                            exists: sourceAvailable,
                            action: onOpenSource
                        )
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, TodoUI.rowVerticalPadding)
        .accessibilityIdentifier("TodoRecordRow_\(todo.id.uuidString)")
    }
}

private struct TodoSourceChip: View {
    let source: TodoSourceReference
    let exists: Bool
    let action: () -> Void

    private var chipTint: Color {
        guard exists else { return Color(.quaternaryLabel) }
        switch source.sourceType {
        case .meeting: return .orange
        case .voiceMemo: return .blue
        case .thoughtDiary: return .purple
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: source.iconName)
                    .font(.system(size: 9, weight: .medium))
                Text(source.sourceType.title)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(chipTint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: TodoUI.chipRadius, style: .continuous)
                    .fill(chipTint.opacity(0.12))
            )
        }
        .buttonStyle(.plain)
        .disabled(!exists)
        .opacity(exists ? 1.0 : 0.5)
    }
}

// MARK: - Add / Edit Sheets

private struct TodoAddSheet: View {
    @Bindable var store: TodoStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var notes = ""
    @State private var scheduledDate: Date?
    @State private var hasScheduledDate = false
    @FocusState private var titleFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("待办事项", text: $title)
                        .focused($titleFocused)
                        .accessibilityIdentifier("TodoAddTitleField")
                }

                Section {
                    TextField("备注（可选）", text: $notes, axis: .vertical)
                        .lineLimit(3...6)
                }

                Section {
                    Toggle("设定日期", isOn: $hasScheduledDate)
                    if hasScheduledDate {
                        DatePicker("日期", selection: Binding(
                            get: { scheduledDate ?? Date() },
                            set: { scheduledDate = $0 }
                        ), displayedComponents: .date)
                    }
                }
            }
            .navigationTitle("添加待办")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.addManualTodo(
                            title: trimmedTitle,
                            notes: trimmedNotes.isEmpty ? nil : trimmedNotes,
                            scheduledDate: hasScheduledDate ? (scheduledDate ?? Date()) : nil
                        )
                        TodoHaptic.imported()
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("TodoAddConfirmButton")
                }
            }
            .onAppear { titleFocused = true }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}

private struct TodoEditSheet: View {
    @Bindable var store: TodoStore
    let todo: TodoRecord
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var notes: String
    @State private var scheduledDate: Date?
    @State private var hasScheduledDate: Bool

    init(store: TodoStore, todo: TodoRecord) {
        self.store = store
        self.todo = todo
        _title = State(initialValue: todo.title)
        _notes = State(initialValue: todo.notes ?? "")
        _scheduledDate = State(initialValue: todo.scheduledDate)
        _hasScheduledDate = State(initialValue: todo.scheduledDate != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("待办事项", text: $title)
                }
                Section {
                    TextField("备注", text: $notes, axis: .vertical)
                        .lineLimit(3...6)
                }
                Section {
                    Toggle("设定日期", isOn: $hasScheduledDate)
                    if hasScheduledDate {
                        DatePicker("日期", selection: Binding(
                            get: { scheduledDate ?? Date() },
                            set: { scheduledDate = $0 }
                        ), displayedComponents: .date)
                    }
                }
            }
            .navigationTitle("编辑待办")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.updateTodo(
                            todo.id,
                            title: trimmedTitle,
                            notes: trimmedNotes.isEmpty ? nil : trimmedNotes,
                            scheduledDate: hasScheduledDate ? (scheduledDate ?? Date()) : nil
                        )
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Undo Toast

private struct TodoUndoToast: View {
    let message: String
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.primary)
            Spacer()
            Button("撤销") {
                onUndo()
            }
            .font(.subheadline.bold())
            .foregroundStyle(.blue)
            .accessibilityIdentifier("TodoUndoButton")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            Capsule()
                .fill(.ultraThickMaterial)
                .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
        )
        .padding(.horizontal, 20)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityIdentifier("TodoUndoToast")
    }
}

// MARK: - Empty / Loading / Banner Components

private struct TodoEmptySectionCard: View {
    var icon: String = "tray"
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 36))
                .foregroundStyle(.tertiary)

            VStack(spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }
}

private struct TodoLoadingCard: View {
    let text: String

    var body: some View {
        HStack(spacing: 12) {
            ProgressView()
                .tint(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 24)
    }
}

private struct TodoInlineBanner: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: TodoUI.bannerRadius, style: .continuous)
                .fill(Color.orange.opacity(0.1))
                .overlay(
                    RoundedRectangle(cornerRadius: TodoUI.bannerRadius, style: .continuous)
                        .stroke(Color.orange.opacity(0.2), lineWidth: 0.5)
                )
        )
    }
}

// MARK: - Recommendation Inbox View

struct TodoRecommendationInboxView: View {
    @Bindable var store: TodoStore
    let onOpenSource: (TodoSourceReference) -> Void
    @State private var undo = TodoUndoState()

    var body: some View {
        Group {
            if store.visibleRecommendations.isEmpty {
                TodoEmptySectionCard(
                    icon: "sparkles",
                    title: "暂无新的推荐",
                    message: "新的会议和备忘更新后会自动出现"
                )
                .accessibilityIdentifier("TodoRecommendationEmptyState")
            } else {
                VStack(spacing: 0) {
                    List {
                        ForEach(store.visibleRecommendations) { recommendation in
                            TodoRecommendationCard(
                                recommendation: recommendation,
                                isSelected: store.selectedRecommendationIDs.contains(recommendation.id),
                                sourceExists: recommendation.primarySource.map(store.sourceStillExists) ?? false,
                                onToggleSelection: {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        store.toggleRecommendationSelection(recommendation.id)
                                    }
                                    TodoHaptic.tap()
                                },
                                onOpenSource: {
                                    if let source = recommendation.primarySource {
                                        onOpenSource(source)
                                    }
                                }
                            )
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    withAnimation(.snappy(duration: 0.3)) {
                                        store.importSingleRecommendation(recommendation.id)
                                    }
                                    TodoHaptic.imported()
                                } label: {
                                    Label("导入", systemImage: "plus")
                                }
                                .tint(.blue)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    let original = recommendation
                                    withAnimation(.snappy(duration: 0.3)) {
                                        store.dismissRecommendation(recommendation.id)
                                    }
                                    undo.trigger(.dismissed(original))
                                } label: {
                                    Label("跳过", systemImage: "xmark")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(TodoUI.background)

                    // Bottom bar: horizontal layout
                    HStack(spacing: 12) {
                        Button {
                            if store.selectedRecommendationIDs.count == store.visibleRecommendations.count {
                                store.clearSelection()
                            } else {
                                store.selectAllVisibleRecommendations()
                            }
                        } label: {
                            Label(
                                store.selectedRecommendationIDs.count == store.visibleRecommendations.count
                                    ? "取消全选" : "全部选择",
                                systemImage: store.selectedRecommendationIDs.count == store.visibleRecommendations.count
                                    ? "checkmark.circle.fill" : "circle"
                            )
                            .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.blue)
                        .accessibilityIdentifier("TodoRecommendationSelectAllButton")

                        Spacer()

                        Button("暂不导入") {
                            store.dismissSelectedRecommendations()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .disabled(store.selectedRecommendationIDs.isEmpty)

                        Button {
                            store.importSelectedRecommendations()
                            TodoHaptic.imported()
                        } label: {
                            Text("导入 (\(store.selectedRecommendationIDs.count))")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 10)
                                .background(
                                    Capsule().fill(
                                        store.selectedRecommendationIDs.isEmpty
                                            ? Color(.systemGray4) : .blue
                                    )
                                )
                        }
                        .disabled(store.selectedRecommendationIDs.isEmpty)
                        .accessibilityIdentifier("TodoRecommendationImportButton")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(.ultraThinMaterial)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if undo.showToast, let action = undo.action {
                TodoUndoToast(
                    message: action.message,
                    onUndo: { undo.performUndo(store: store) }
                )
                .padding(.bottom, 80)
            }
        }
        .background(TodoUI.background)
        .navigationTitle("推荐导入")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            undo.cancelPending()
        }
    }

}

// MARK: - Recommendation Card

private struct TodoRecommendationCard: View {
    let recommendation: TodoRecommendation
    let isSelected: Bool
    let sourceExists: Bool
    let onToggleSelection: () -> Void
    let onOpenSource: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggleSelection) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: TodoUI.checkboxSize))
                    .foregroundStyle(isSelected ? .blue : Color(.tertiaryLabel))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
            .accessibilityIdentifier("TodoRecommendationToggle_\(recommendation.id.uuidString)")

            VStack(alignment: .leading, spacing: 4) {
                Text(recommendation.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: TodoUI.metaSpacing) {
                    if let assignee = recommendation.assignee, !assignee.isEmpty {
                        Label(assignee, systemImage: "person.fill")
                    }
                    if let suggestedDate = recommendation.suggestedDate {
                        Label(TodoDateFormatters.shortDate.string(from: suggestedDate), systemImage: "calendar")
                    }
                    if let source = recommendation.primarySource {
                        TodoSourceChip(
                            source: source,
                            exists: sourceExists,
                            action: onOpenSource
                        )
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                if let reason = recommendation.reason, !reason.isEmpty {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(TodoUI.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: TodoUI.cardRadius, style: .continuous)
                .fill(isSelected ? Color.blue.opacity(0.06) : TodoUI.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: TodoUI.cardRadius, style: .continuous)
                .stroke(
                    isSelected ? Color.blue.opacity(0.4) : Color.clear,
                    lineWidth: isSelected ? 1.5 : 0
                )
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("TodoRecommendationCard_\(recommendation.id.uuidString)")
    }
}

// MARK: - Smart List Detail View

struct TodoSmartListDetailView: View {
    let kind: TodoSmartList
    @Bindable var store: TodoStore
    let onOpenSource: (TodoSourceReference) -> Void
    @State private var searchText = ""
    @State private var editingTodo: TodoRecord?
    @State private var undo = TodoUndoState()
    @Environment(\.editMode) private var editMode

    private var filteredSections: [TodoListSection] {
        let sections = store.sections(for: kind)
        guard !searchText.isEmpty else { return sections }
        return sections.compactMap { section in
            let filtered = section.items.filter { matchesSearch($0) }
            return filtered.isEmpty ? nil : TodoListSection(id: section.id, title: section.title, items: filtered)
        }
    }

    private func matchesSearch(_ todo: TodoRecord) -> Bool {
        guard !searchText.isEmpty else { return true }
        let query = searchText
        return todo.title.localizedCaseInsensitiveContains(query)
            || (todo.assignee?.localizedCaseInsensitiveContains(query) ?? false)
            || (todo.notes?.localizedCaseInsensitiveContains(query) ?? false)
    }

    var body: some View {
        Group {
            if filteredSections.isEmpty && searchText.isEmpty {
                TodoEmptySectionCard(
                    icon: emptyIcon(for: kind),
                    title: "\(kind.title)里还没有内容",
                    message: emptyMessage(for: kind)
                )
            } else {
                List {
                    ForEach(filteredSections) { section in
                        Section(section.title) {
                            ForEach(section.items) { todo in
                                TodoRecentRow(
                                    todo: todo,
                                    onToggle: {
                                        let original = todo
                                        let wasCompleted = todo.isCompleted
                                        withAnimation(.snappy(duration: 0.3)) {
                                            store.toggleCompleted(todo.id)
                                        }
                                        if wasCompleted {
                                            TodoHaptic.uncompleted()
                                        } else {
                                            TodoHaptic.completed()
                                            undo.trigger(.completed(original))
                                        }
                                    },
                                    onOpenSource: {
                                        if let source = todo.primarySource {
                                            onOpenSource(source)
                                        }
                                    },
                                    sourceAvailable: todo.primarySource.map(store.sourceStillExists) ?? false
                                )
                                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        let original = todo
                                        withAnimation(.easeInOut(duration: 0.3)) {
                                            store.deleteTodo(todo.id)
                                        }
                                        TodoHaptic.deleted()
                                        undo.trigger(.deleted(original))
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    Button {
                                        let original = todo
                                        let wasCompleted = todo.isCompleted
                                        withAnimation(.snappy(duration: 0.3)) {
                                            store.toggleCompleted(todo.id)
                                        }
                                        if wasCompleted {
                                            TodoHaptic.uncompleted()
                                        } else {
                                            TodoHaptic.completed()
                                            undo.trigger(.completed(original))
                                        }
                                    } label: {
                                        Label(
                                            todo.isCompleted ? "取消完成" : "完成",
                                            systemImage: todo.isCompleted ? "arrow.uturn.backward" : "checkmark"
                                        )
                                    }
                                    .tint(.green)
                                }
                                .contextMenu {
                                    Button {
                                        let original = todo
                                        let wasCompleted = todo.isCompleted
                                        withAnimation { store.toggleCompleted(todo.id) }
                                        if wasCompleted {
                                            TodoHaptic.uncompleted()
                                        } else {
                                            TodoHaptic.completed()
                                            undo.trigger(.completed(original))
                                        }
                                    } label: {
                                        Label(
                                            todo.isCompleted ? "取消完成" : "标记为完成",
                                            systemImage: todo.isCompleted ? "arrow.uturn.backward" : "checkmark.circle"
                                        )
                                    }

                                    Button {
                                        editingTodo = todo
                                    } label: {
                                        Label("编辑", systemImage: "pencil")
                                    }

                                    if let source = todo.primarySource, store.sourceStillExists(source) {
                                        Button {
                                            onOpenSource(source)
                                        } label: {
                                            Label("查看来源", systemImage: "link")
                                        }
                                    }

                                    Divider()

                                    Button(role: .destructive) {
                                        let original = todo
                                        withAnimation(.easeInOut(duration: 0.3)) {
                                            store.deleteTodo(todo.id)
                                        }
                                        TodoHaptic.deleted()
                                        undo.trigger(.deleted(original))
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                            .onDelete { offsets in
                                let items = section.items
                                for offset in offsets {
                                    let todo = items[offset]
                                    store.deleteTodo(todo.id)
                                    undo.trigger(.deleted(todo))
                                }
                                TodoHaptic.deleted()
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(TodoUI.background)
                .searchable(text: $searchText, prompt: "搜索\(kind.title)")
            }
        }
        .overlay(alignment: .bottom) {
            if undo.showToast, let action = undo.action {
                TodoUndoToast(
                    message: action.message,
                    onUndo: { undo.performUndo(store: store) }
                )
                .padding(.bottom, 16)
            }
        }
        .sheet(item: $editingTodo) { todo in
            TodoEditSheet(store: store, todo: todo)
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .background(TodoUI.background)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !filteredSections.flatMap(\.items).isEmpty {
                    EditButton()
                }
            }
        }
        .refreshable {
            store.refresh()
        }
        .onDisappear {
            undo.cancelPending()
        }
        .accessibilityIdentifier("TodoSmartListDetailView_\(kind.rawValue)")
    }

    private func emptyIcon(for kind: TodoSmartList) -> String {
        switch kind {
        case .today: return "sun.max"
        case .scheduled: return "calendar.badge.clock"
        case .all: return "tray"
        case .completed: return "checkmark.seal"
        }
    }

    private func emptyMessage(for kind: TodoSmartList) -> String {
        switch kind {
        case .today: return "今天没有需要推进的事项"
        case .scheduled: return "还没有带时间线索的任务"
        case .all: return "先从推荐导入里挑一些任务"
        case .completed: return "完成后的任务会出现在这里"
        }
    }

}

struct TodoListSection: Identifiable, Hashable {
    let id: String
    let title: String
    let items: [TodoRecord]
}

// MARK: - TodoStore

@Observable
@MainActor
final class TodoStore {
    private(set) var recommendations: [TodoRecommendation] = []
    private(set) var todos: [TodoRecord] = []
    private(set) var isLoading = false
    var inlineErrorMessage: String?
    var selectedRecommendationIDs = Set<UUID>()

    private let storage: TodoStorage
    private let recommendationService: TodoRecommendationService

    init(
        storage: TodoStorage = .shared,
        recommendationService: TodoRecommendationService = .shared
    ) {
        self.storage = storage
        self.recommendationService = recommendationService
    }

    var errorBanner: String? { inlineErrorMessage }

    var visibleRecommendations: [TodoRecommendation] {
        recommendations
            .filter { $0.status == .new }
            .sorted { $0.sourceDate > $1.sourceDate }
    }

    var counts: TodoCounts {
        TodoCounts(
            today: todos(for: .today).count,
            scheduled: todos(for: .scheduled).count,
            all: todos(for: .all).count,
            completed: todos(for: .completed).count
        )
    }

    var previewTodos: [TodoRecord] {
        Array(todos(for: .all).prefix(5))
    }

    var homeSnapshot: TodoHomeSnapshot {
        TodoHomeSnapshot(
            counts: counts,
            recommendations: Array(visibleRecommendations.prefix(5)),
            recentTodos: previewTodos
        )
    }

    func load() {
        isLoading = true
        inlineErrorMessage = nil

        if let seed = loadSeedFromEnvironment() {
            recommendations = seed.recommendations
            todos = seed.todos.sorted(by: Self.todoSort)
            selectedRecommendationIDs.removeAll()
            isLoading = false
            return
        }

        recommendations = storage.loadRecommendations()
        todos = storage.loadTodos().sorted(by: Self.todoSort)
        refresh()
    }

    func refresh() {
        do {
            try refreshRecommendations()
            inlineErrorMessage = nil
        } catch {
            inlineErrorMessage = "推荐任务刷新失败：\(error.localizedDescription)"
            isLoading = false
        }
    }

    func refreshRecommendations() throws {
        isLoading = true
        let generated = try recommendationService.generateRecommendations(existing: recommendations, todos: todos)
        recommendations = generated
        try storage.saveRecommendations(generated)
        try storage.saveTodos(todos)
        selectedRecommendationIDs = selectedRecommendationIDs.intersection(Set(generated.map(\.id)))
        isLoading = false
    }

    func toggleRecommendationSelection(_ recommendationID: UUID) {
        if selectedRecommendationIDs.contains(recommendationID) {
            selectedRecommendationIDs.remove(recommendationID)
        } else {
            selectedRecommendationIDs.insert(recommendationID)
        }
    }

    func selectAllVisibleRecommendations() {
        selectedRecommendationIDs = Set(visibleRecommendations.map(\.id))
    }

    func clearSelection() {
        selectedRecommendationIDs.removeAll()
    }

    func importSelectedRecommendations() {
        let selected = visibleRecommendations.filter { selectedRecommendationIDs.contains($0.id) }
        guard !selected.isEmpty else { return }

        let now = Date()
        let existingImportedKeys = Set(todos.compactMap(\.recommendationStableKey))

        for recommendation in selected where !existingImportedKeys.contains(recommendation.stableKey) {
            todos.append(
                TodoRecord(
                    id: UUID(),
                    recommendationStableKey: recommendation.stableKey,
                    title: recommendation.title,
                    notes: recommendation.reason,
                    sourceReferences: recommendation.sourceReferences,
                    scheduledDate: recommendation.suggestedDate,
                    completedAt: nil,
                    assignee: recommendation.assignee,
                    tags: recommendation.tags,
                    createdAt: now,
                    updatedAt: now
                )
            )
        }

        for index in recommendations.indices where selectedRecommendationIDs.contains(recommendations[index].id) {
            recommendations[index].status = .imported
            recommendations[index].updatedAt = now
        }

        todos.sort(by: Self.todoSort)
        selectedRecommendationIDs.removeAll()
        saveOrReport()
    }

    func dismissSelectedRecommendations() {
        guard !selectedRecommendationIDs.isEmpty else { return }
        let now = Date()
        for index in recommendations.indices where selectedRecommendationIDs.contains(recommendations[index].id) {
            recommendations[index].status = .dismissed
            recommendations[index].updatedAt = now
        }
        selectedRecommendationIDs.removeAll()
        saveOrReport()
    }

    func importSingleRecommendation(_ recommendationID: UUID) {
        guard let recommendation = visibleRecommendations.first(where: { $0.id == recommendationID }) else { return }
        let now = Date()
        let existingImportedKeys = Set(todos.compactMap(\.recommendationStableKey))
        guard !existingImportedKeys.contains(recommendation.stableKey) else { return }

        todos.append(TodoRecord(
            id: UUID(),
            recommendationStableKey: recommendation.stableKey,
            title: recommendation.title,
            notes: recommendation.reason,
            sourceReferences: recommendation.sourceReferences,
            scheduledDate: recommendation.suggestedDate,
            completedAt: nil,
            assignee: recommendation.assignee,
            tags: recommendation.tags,
            createdAt: now,
            updatedAt: now
        ))

        if let index = recommendations.firstIndex(where: { $0.id == recommendationID }) {
            recommendations[index].status = .imported
            recommendations[index].updatedAt = now
        }

        todos.sort(by: Self.todoSort)
        saveOrReport()
    }

    func dismissRecommendation(_ recommendationID: UUID) {
        guard let index = recommendations.firstIndex(where: { $0.id == recommendationID }) else { return }
        recommendations[index].status = .dismissed
        recommendations[index].updatedAt = Date()
        saveOrReport()
    }

    func addManualTodo(title: String, notes: String?, scheduledDate: Date?) {
        let now = Date()
        let todo = TodoRecord(
            id: UUID(),
            recommendationStableKey: nil,
            title: title,
            notes: notes,
            sourceReferences: [],
            scheduledDate: scheduledDate,
            completedAt: nil,
            assignee: nil,
            tags: [],
            createdAt: now,
            updatedAt: now
        )
        todos.append(todo)
        todos.sort(by: Self.todoSort)
        saveOrReport()
    }

    func updateTodo(_ todoID: UUID, title: String, notes: String?, scheduledDate: Date?) {
        guard let index = todos.firstIndex(where: { $0.id == todoID }) else { return }
        todos[index].title = title
        todos[index].notes = notes
        todos[index].scheduledDate = scheduledDate
        todos[index].updatedAt = Date()
        todos.sort(by: Self.todoSort)
        saveOrReport()
    }

    func deleteTodo(_ todoID: UUID) {
        todos.removeAll { $0.id == todoID }
        saveOrReport()
    }

    func restoreTodo(_ todo: TodoRecord) {
        if let index = todos.firstIndex(where: { $0.id == todo.id }) {
            // Undo completed: replace with original state
            todos[index] = todo
        } else {
            // Undo deleted: re-insert
            todos.append(todo)
        }
        todos.sort(by: Self.todoSort)
        saveOrReport()
    }

    func restoreRecommendation(_ recommendation: TodoRecommendation) {
        guard let index = recommendations.firstIndex(where: { $0.id == recommendation.id }) else { return }
        recommendations[index].status = .new
        recommendations[index].updatedAt = Date()
        saveOrReport()
    }

    func toggleCompleted(_ todoID: UUID) {
        toggleTodoCompletion(todoID)
    }

    func toggleTodoCompletion(_ todoID: UUID) {
        guard let index = todos.firstIndex(where: { $0.id == todoID }) else { return }
        todos[index].completedAt = todos[index].completedAt == nil ? Date() : nil
        todos[index].updatedAt = Date()
        todos.sort(by: Self.todoSort)
        saveOrReport()
    }

    func sections(for kind: TodoSmartList) -> [TodoListSection] {
        let items = todos(for: kind)
        guard !items.isEmpty else { return [] }

        switch kind {
        case .completed:
            return [TodoListSection(id: "completed", title: "已完成", items: items)]
        case .today:
            return [TodoListSection(id: "today", title: "今天", items: items)]
        case .scheduled:
            let grouped = Dictionary(grouping: items) { todo -> String in
                guard let date = todo.scheduledDate else { return "未定" }
                return TodoDateFormatters.sectionDate.string(from: date)
            }
            return grouped.keys.sorted().map { key in
                TodoListSection(id: "scheduled-\(key)", title: key, items: grouped[key]?.sorted(by: Self.todoSort) ?? [])
            }
        case .all:
            let grouped = Dictionary(grouping: items) { todo in
                todo.primarySource?.sourceType.title ?? "其他"
            }
            return grouped.keys.sorted().map { key in
                TodoListSection(id: "all-\(key)", title: key, items: grouped[key]?.sorted(by: Self.todoSort) ?? [])
            }
        }
    }

    func todos(for smartList: TodoSmartList) -> [TodoRecord] {
        switch smartList {
        case .today:
            return todos.filter { !$0.isCompleted && Self.isToday($0) }
        case .scheduled:
            return todos.filter { !$0.isCompleted && $0.scheduledDate != nil }
        case .all:
            return todos.filter { !$0.isCompleted }
        case .completed:
            return todos.filter(\.isCompleted)
        }
    }

    func sourceStillExists(_ source: TodoSourceReference) -> Bool {
        switch source.navigationTarget {
        case .meeting(let id):
            return MeetingStorage.shared.loadMeeting(id: id) != nil
        case .voiceMemo(let id):
            return VoiceMemoStorage.shared.loadMemo(id: id) != nil
        case .thoughtDiaryTimeline:
            return true
        }
    }

    private func loadSeedFromEnvironment() -> TodoRecommendationSeed? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let json = ProcessInfo.processInfo.environment["UITestTodoSeed"],
           let data = json.data(using: .utf8),
           let seed = try? decoder.decode(TodoRecommendationSeed.self, from: data) {
            return seed
        }

        let recommendationSeed = ProcessInfo.processInfo.environment["UITestTodoRecommendationsSeed"]
        let todoSeed = ProcessInfo.processInfo.environment["UITestTodoTodosSeed"]
        guard recommendationSeed != nil || todoSeed != nil else { return nil }

        let recommendations = recommendationSeed
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? decoder.decode([TodoRecommendation].self, from: $0) } ?? []
        let todos = todoSeed
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? decoder.decode([TodoRecord].self, from: $0) } ?? []

        return TodoRecommendationSeed(recommendations: recommendations, todos: todos)
    }

    private func saveOrReport() {
        do {
            try storage.saveRecommendations(recommendations)
            try storage.saveTodos(todos)
        } catch {
            inlineErrorMessage = "待办数据保存失败，请稍后再试。"
        }
    }

    private static func isToday(_ todo: TodoRecord) -> Bool {
        if let date = todo.scheduledDate {
            return Calendar.current.isDateInToday(date)
        }
        return Calendar.current.isDateInToday(todo.createdAt)
    }

    private static func todoSort(lhs: TodoRecord, rhs: TodoRecord) -> Bool {
        switch (lhs.completedAt, rhs.completedAt) {
        case (.none, .some):
            return true
        case (.some, .none):
            return false
        case (.some(let left), .some(let right)):
            return left > right
        case (.none, .none):
            let lhsDate = lhs.scheduledDate ?? lhs.createdAt
            let rhsDate = rhs.scheduledDate ?? rhs.createdAt
            return lhsDate > rhsDate
        }
    }
}

// MARK: - TodoRecommendationService

final class TodoRecommendationService {
    static let shared = TodoRecommendationService()

    private init() {}

    func generateRecommendations(existing: [TodoRecommendation], todos: [TodoRecord]) throws -> [TodoRecommendation] {
        let meetings = MeetingStorage.shared.loadAllMeetings()
        let memos = VoiceMemoStorage.shared.loadAllMemos()
        let snapshot = ThoughtDiaryService.shared.loadSnapshot()

        let existingByStableKey = Dictionary(uniqueKeysWithValues: existing.map { ($0.stableKey, $0) })
        let importedKeys = Set(todos.compactMap(\.recommendationStableKey))
        var merged: [String: TodoRecommendation] = [:]

        for meeting in meetings {
            guard let summary = meeting.summary else { continue }
            for actionItem in summary.actionItems {
                let title = normalizedDisplayText(actionItem.description)
                guard !title.isEmpty else { continue }
                let normalized = normalize(title)
                let stableKey = stableKey(for: normalized)
                let source = TodoSourceReference(
                    sourceType: .meeting,
                    sourceRecordID: meeting.id,
                    sourceTitle: meeting.title,
                    sourceDate: meeting.createdAt,
                    summary: summary.overview
                )
                merge(
                    &merged,
                    recommendation: TodoRecommendation(
                        id: existingByStableKey[stableKey]?.id ?? UUID(),
                        stableKey: stableKey,
                        title: title,
                        normalizedTitle: normalized,
                        status: importedKeys.contains(stableKey) ? .imported : (existingByStableKey[stableKey]?.status ?? .new),
                        originKind: .meetingActionItem,
                        sourceReferences: [source],
                        suggestedDate: parseSuggestedDate(from: actionItem.deadline, fallback: meeting.createdAt),
                        assignee: actionItem.assignee,
                        tags: compactTags(meeting.tags ?? [], fallbackType: .meeting),
                        reason: "来自会议摘要中的行动项",
                        sourceFingerprint: fingerprint(title: title, sources: [source]),
                        createdAt: existingByStableKey[stableKey]?.createdAt ?? Date(),
                        updatedAt: Date()
                    )
                )
            }
        }

        for memo in memos {
            for checkbox in parseCheckboxItems(from: memo.organizedContent ?? memo.rawTranscript) {
                let title = normalizedDisplayText(checkbox)
                guard !title.isEmpty else { continue }
                let normalized = normalize(title)
                let stableKey = stableKey(for: normalized)
                let source = TodoSourceReference(
                    sourceType: .voiceMemo,
                    sourceRecordID: memo.id,
                    sourceTitle: memo.title,
                    sourceDate: memo.createdAt,
                    summary: memo.preview
                )
                merge(
                    &merged,
                    recommendation: TodoRecommendation(
                        id: existingByStableKey[stableKey]?.id ?? UUID(),
                        stableKey: stableKey,
                        title: title,
                        normalizedTitle: normalized,
                        status: importedKeys.contains(stableKey) ? .imported : (existingByStableKey[stableKey]?.status ?? .new),
                        originKind: .voiceMemoCheckbox,
                        sourceReferences: [source],
                        suggestedDate: nil,
                        assignee: nil,
                        tags: compactTags(memo.tags ?? [], fallbackType: .voiceMemo),
                        reason: "来自语音备忘整理中的待办项",
                        sourceFingerprint: fingerprint(title: title, sources: [source]),
                        createdAt: existingByStableKey[stableKey]?.createdAt ?? Date(),
                        updatedAt: Date()
                    )
                )
            }
        }

        if let snapshot {
            for milestone in snapshot.milestones {
                guard let nextStep = milestone.nextStep?.trimmingCharacters(in: .whitespacesAndNewlines), !nextStep.isEmpty else { continue }
                let title = normalizedDisplayText(nextStep)
                let normalized = normalize(title)
                let stableKey = stableKey(for: normalized)
                let source = TodoSourceReference(
                    sourceType: .thoughtDiary,
                    thoughtDiaryThreadID: milestone.threadID,
                    thoughtDiaryMilestoneID: milestone.id,
                    sourceTitle: milestone.displayTitle,
                    sourceDate: milestone.anchorDate,
                    summary: milestone.detailSummary
                )
                merge(
                    &merged,
                    recommendation: TodoRecommendation(
                        id: existingByStableKey[stableKey]?.id ?? UUID(),
                        stableKey: stableKey,
                        title: title,
                        normalizedTitle: normalized,
                        status: importedKeys.contains(stableKey) ? .imported : (existingByStableKey[stableKey]?.status ?? .new),
                        originKind: .thoughtDiaryMilestone,
                        sourceReferences: [source],
                        suggestedDate: nil,
                        assignee: nil,
                        tags: compactTags(milestone.sourceTypes.map(\.displayName), fallbackType: .thoughtDiary),
                        reason: "来自思想日记里程碑中的下一步",
                        sourceFingerprint: fingerprint(title: title, sources: [source]),
                        createdAt: existingByStableKey[stableKey]?.createdAt ?? Date(),
                        updatedAt: Date()
                    )
                )
            }
        }

        return merged.values
            .map { recommendation in
                var updated = recommendation
                if importedKeys.contains(updated.stableKey) {
                    updated.status = .imported
                }
                updated.sourceFingerprint = fingerprint(title: updated.title, sources: updated.sourceReferences)
                return updated
            }
            .sorted { $0.sourceDate > $1.sourceDate }
    }

    private func merge(_ merged: inout [String: TodoRecommendation], recommendation: TodoRecommendation) {
        if var existing = merged[recommendation.stableKey] {
            existing.sourceReferences = Array(Set(existing.sourceReferences + recommendation.sourceReferences))
                .sorted { $0.sourceDate > $1.sourceDate }
            existing.updatedAt = max(existing.updatedAt, recommendation.updatedAt)
            existing.reason = mergeReason(existing.reason, recommendation.reason)
            existing.tags = Array(Set(existing.tags + recommendation.tags)).sorted()
            existing.sourceFingerprint = fingerprint(title: existing.title, sources: existing.sourceReferences)
            if existing.status != .imported {
                existing.status = recommendation.status
            }
            merged[recommendation.stableKey] = existing
        } else {
            merged[recommendation.stableKey] = recommendation
        }
    }

    private func mergeReason(_ lhs: String?, _ rhs: String?) -> String? {
        switch (lhs, rhs) {
        case let (.some(left), .some(right)):
            return left.contains(right) ? left : left + "；" + right
        case let (.some(left), .none):
            return left
        case let (.none, .some(right)):
            return right
        case (.none, .none):
            return nil
        }
    }

    private func compactTags(_ tags: [String], fallbackType: TodoSourceType) -> [String] {
        let cleaned = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return Array(Set(cleaned + [fallbackType.title])).sorted()
    }

    private func parseCheckboxItems(from content: String) -> [String] {
        content.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- [ ]") else { return nil }
            let text = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : text
        }
    }

    private func normalizedDisplayText(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalize(_ text: String) -> String {
        normalizedDisplayText(text)
            .folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: Locale(identifier: "zh_CN"))
            .lowercased()
    }

    private func stableKey(for normalizedTitle: String) -> String {
        let digest = SHA256.hash(data: Data(normalizedTitle.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func fingerprint(title: String, sources: [TodoSourceReference]) -> String {
        let payload = title + "::" + sources
            .sorted { $0.sourceDate > $1.sourceDate }
            .map { "\($0.sourceType.rawValue):\($0.sourceRecordID?.uuidString ?? "thought"):\($0.sourceTitle)" }
            .joined(separator: "|")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func parseSuggestedDate(from deadline: String?, fallback: Date) -> Date? {
        guard let deadline else { return nil }
        let calendar = Calendar.current
        if deadline.contains("今天") {
            return calendar.startOfDay(for: fallback)
        }
        if deadline.contains("明天") {
            return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: fallback))
        }
        return nil
    }
}
