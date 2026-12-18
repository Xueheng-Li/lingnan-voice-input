import SwiftUI
import UIKit

// MARK: - Model

enum ToastStyle {
    case success, info, error

    var iconName: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    var iconColor: Color {
        switch self {
        case .success: return .green
        case .info: return .accentColor
        case .error: return .orange
        }
    }
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let style: ToastStyle
    let duration: TimeInterval
    let dedupKey: String?

    static func == (lhs: ToastMessage, rhs: ToastMessage) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Center

@MainActor
final class ToastCenter: ObservableObject {
    static let shared = ToastCenter()

    @Published private(set) var current: ToastMessage?
    private var dismissTask: Task<Void, Never>?
    private var lastShown: [String: Date] = [:]

    private init() {}

    func show(_ text: String,
              style: ToastStyle = .success,
              duration: TimeInterval = 2.5,
              dedupKey: String? = nil,
              haptic: Bool = true) {
        // Dedup: same key within 3s -> skip
        if let key = dedupKey, let last = lastShown[key],
           Date().timeIntervalSince(last) < 3 {
            return
        }
        if let key = dedupKey { lastShown[key] = Date() }

        let message = ToastMessage(text: text, style: style, duration: duration, dedupKey: dedupKey)
        current = message

        if haptic {
            let generator = UINotificationFeedbackGenerator()
            switch style {
            case .success: generator.notificationOccurred(.success)
            case .info:    generator.notificationOccurred(.warning)
            case .error:   generator.notificationOccurred(.error)
            }
        }

        UIAccessibility.post(notification: .announcement, argument: text)

        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.dismiss(id: message.id) }
        }
    }

    func dismiss(id: UUID? = nil) {
        if let id, current?.id != id { return }
        current = nil
        dismissTask?.cancel()
        dismissTask = nil
    }
}

// MARK: - View

struct ToastOverlay: View {
    @ObservedObject private var center = ToastCenter.shared

    var body: some View {
        // Top-anchored overlay. Only the toast card consumes hits (for tap-/swipe-to-dismiss);
        // the rest of the screen passes through to the underlying UI.
        VStack {
            if let msg = center.current {
                toastCard(msg)
                    .frame(maxWidth: 480)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: center.current)
        // No global allowsHitTesting modifier here: the trailing Spacer above
        // disables hit-testing for empty space, while the toast card stays interactive.
    }

    @ViewBuilder
    private func toastCard(_ msg: ToastMessage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: msg.style.iconName)
                .foregroundStyle(msg.style.iconColor)
                .font(.body.weight(.semibold))
                .accessibilityHidden(true)
            Text(msg.text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 4)
        .contentShape(Rectangle())
        .onTapGesture { ToastCenter.shared.dismiss() }
        .gesture(
            DragGesture(minimumDistance: 8)
                .onEnded { value in
                    if value.translation.height < -12 { ToastCenter.shared.dismiss() }
                }
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(msg.text))
        .accessibilityHint(Text("点按或上滑关闭"))
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Mounting

extension View {
    /// Mount once at root view (e.g. MainTabView).
    func toastHost() -> some View {
        ZStack(alignment: .top) {
            self
            ToastOverlay()
        }
    }
}
