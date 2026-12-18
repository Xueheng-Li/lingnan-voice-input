import UIKit

/// R2: minimal UIApplicationDelegate wired into SwiftUI via `@UIApplicationDelegateAdaptor`.
/// Its sole job is承接 background URLSession 完成事件——系统在 app 被 nsurlsessiond 唤醒、
/// 后台上传完成/失败时回调本方法。必须存下 completionHandler，待 uploader 的
/// `urlSessionDidFinishEvents` 全部回放完再调用它——否则系统警告并可能杀进程。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == AsrJobUploader.sessionIdentifier else {
            completionHandler()
            return
        }
        // P2-6：若系统在上一批事件 didFinishEvents 之前二次唤醒，先调掉旧 handler 再覆盖，
        // 避免旧 handler 永不被调（系统警告 / 可能杀进程）。iOS 通常合并为单次，此为防御。
        if let pending = AsrJobUploader.shared.backgroundCompletionHandler {
            pending()
        }
        AsrJobUploader.shared.backgroundCompletionHandler = completionHandler
        // 确保 session 已 rejoin（activate 幂等），回调才有 delegate 承接。
        // 唤醒可能早于 App.init 的 activate()。
        AsrJobUploader.shared.activate()
    }
}
