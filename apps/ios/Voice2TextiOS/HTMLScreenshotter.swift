import WebKit

// MARK: - Export Error

enum ExportError: LocalizedError {
    case screenshotFailed

    var errorDescription: String? {
        switch self {
        case .screenshotFailed:
            return "图片生成失败"
        }
    }
}

// MARK: - HTML Screenshotter

@MainActor
final class HTMLScreenshotter {
    static let maxHeight: CGFloat = 10000
    static let renderWidth: CGFloat = 390

    static func render(html: String) async throws -> Data {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: renderWidth, height: 1))
        webView.isOpaque = false
        webView.backgroundColor = .white

        let awaiter = NavigationAwaiter()
        webView.navigationDelegate = awaiter
        webView.loadHTMLString(html, baseURL: nil)
        try await awaiter.waitForFinish()

        let heightResult = try await webView.evaluateJavaScript("document.body.scrollHeight")
        let contentHeight = min(CGFloat((heightResult as? NSNumber)?.doubleValue ?? 1), maxHeight)
        webView.frame.size.height = contentHeight

        // Allow layout to settle
        try await Task.sleep(nanoseconds: 100_000_000) // 0.1s

        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: Double(renderWidth))
        let image = try await webView.takeSnapshot(configuration: config)

        guard let pngData = image.pngData() else {
            throw ExportError.screenshotFailed
        }
        return pngData
    }
}

// MARK: - Navigation Awaiter

private final class NavigationAwaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    func waitForFinish() async throws {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(throwing: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(throwing: error)
    }
}
