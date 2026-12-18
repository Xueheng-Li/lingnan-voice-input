import XCTest

final class ScreenshotTests: XCTestCase {
    let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = true
        app.launch()
    }

    func testCaptureAllTabs() throws {
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 5))

        tabBar.buttons["待办"].tap()
        sleep(1)
        saveScreenshot(name: "tab2_todo")

        // Tab 2: Meeting Recording (list + FAB)
        tabBar.buttons["会议录音"].tap()
        sleep(1)
        saveScreenshot(name: "tab3_meeting_record")

        // Tab 3: Voice Memo
        tabBar.buttons["语音备忘"].tap()
        sleep(1)
        saveScreenshot(name: "tab4_voice_memo")
    }

    private func saveScreenshot(name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let data = screenshot.pngRepresentation
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lingnan-voice-screenshots")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("\(name).png").path
        FileManager.default.createFile(atPath: path, contents: data)
    }
}
