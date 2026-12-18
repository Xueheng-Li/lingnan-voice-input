import XCTest
@testable import Voice2Text

/// Pure-logic tests for `RecordingMode`. No AVFoundation / ScreenCaptureKit / permission
/// dependency, so these run headless in-target with no entitlements.
final class RecordingModeTests: XCTestCase {

    func testNeedsSystemAudioMatrix() {
        XCTAssertTrue(RecordingMode.auto.needsSystemAudio)
        XCTAssertTrue(RecordingMode.systemPlusMic.needsSystemAudio)
        XCTAssertFalse(RecordingMode.micOnly.needsSystemAudio)
        XCTAssertTrue(RecordingMode.systemOnly.needsSystemAudio)
    }

    func testNeedsMicrophoneMatrix() {
        XCTAssertTrue(RecordingMode.auto.needsMicrophone)
        XCTAssertTrue(RecordingMode.systemPlusMic.needsMicrophone)
        XCTAssertTrue(RecordingMode.micOnly.needsMicrophone)
        XCTAssertFalse(RecordingMode.systemOnly.needsMicrophone)
    }

    func testAllowsSilentDegradeToMicMatrix() {
        XCTAssertTrue(RecordingMode.auto.allowsSilentDegradeToMic)
        XCTAssertFalse(RecordingMode.systemPlusMic.allowsSilentDegradeToMic)
        XCTAssertFalse(RecordingMode.micOnly.allowsSilentDegradeToMic)
        XCTAssertFalse(RecordingMode.systemOnly.allowsSilentDegradeToMic)
    }

    func testRawValueRoundTripAndDefault() {
        for mode in RecordingMode.allCases {
            XCTAssertEqual(RecordingMode(rawValue: mode.rawValue), mode)
        }
        // Unknown / corrupt persisted value → caller falls back to .auto.
        XCTAssertNil(RecordingMode(rawValue: "garbage"))
    }

    func testAllCasesCoverage() {
        XCTAssertEqual(RecordingMode.allCases.count, 4)
        XCTAssertEqual(Set(RecordingMode.allCases), [.auto, .systemPlusMic, .micOnly, .systemOnly])
    }

    func testTitlesAndSubtitlesNonEmpty() {
        for mode in RecordingMode.allCases {
            XCTAssertFalse(mode.title.isEmpty)
            XCTAssertFalse(mode.subtitle.isEmpty)
        }
    }
}
