import Testing
import Foundation
@testable import Voice2TextiOS

@Suite("WatchCaptureMetadata round-trip + defensive decode")
struct WatchCaptureMetadataTests {

    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let fixedUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    // MARK: 1. dict round-trip + plist-native types

    @Test("toMetadataDictionary → init?(metadata:) round-trips equal; values are plist-native")
    func roundTripDictionary() {
        let original = WatchCaptureMetadata(
            captureId: fixedUUID, channel: .meeting, recordedAt: fixedDate,
            durationSeconds: 12.5, sampleRate: 16000, channels: 1, schemaVersion: 1)
        let dict = original.toMetadataDictionary()
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out == original)

        #expect(dict["captureId"] is String)
        #expect(dict["recordedAt"] is Double)
        #expect(dict["channel"] is String)
        #expect(dict["sampleRate"] is Int)
    }

    // MARK: 2. channel enum mapping (wire raw strings load-bearing)

    @Test("channel raw strings are the wire contract and survive round-trip")
    func channelEnumMapping() {
        for ch in [WatchCaptureChannel.voiceMemo, .meeting] {
            let original = WatchCaptureMetadata(
                captureId: fixedUUID, channel: ch, recordedAt: fixedDate, durationSeconds: 1)
            let dict = original.toMetadataDictionary()
            let out = WatchCaptureMetadata(metadata: dict)
            #expect(out?.channel == ch)
            #expect(dict["channel"] as? String == ch.rawValue)
        }
        #expect(WatchCaptureChannel.voiceMemo.rawValue == "voiceMemo")
        #expect(WatchCaptureChannel.meeting.rawValue == "meeting")
    }

    // MARK: 3-4. captureId is the only fatal-missing field

    @Test("missing captureId → nil")
    func missingCaptureIdFatal() {
        let dict: [String: Any] = ["channel": "meeting", "recordedAt": 1.0]
        #expect(WatchCaptureMetadata(metadata: dict) == nil)
    }

    @Test("garbage (non-UUID) captureId → nil")
    func garbageCaptureIdFatal() {
        let dict: [String: Any] = ["captureId": "not-a-uuid"]
        #expect(WatchCaptureMetadata(metadata: dict) == nil)
    }

    // MARK: 5-6. channel defaults

    @Test("missing channel defaults to .voiceMemo")
    func missingChannelDefaultsVoiceMemo() {
        let dict: [String: Any] = ["captureId": fixedUUID.uuidString]
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out?.channel == .voiceMemo)
    }

    @Test("unknown channel defaults to .voiceMemo")
    func unknownChannelDefaultsVoiceMemo() {
        let dict: [String: Any] = ["captureId": fixedUUID.uuidString, "channel": "telepathy"]
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out?.channel == .voiceMemo)
    }

    // MARK: 7. optional-field defaults

    @Test("missing optional fields fall back to sane defaults")
    func missingOptionalFieldsDefaults() {
        let dict: [String: Any] = ["captureId": fixedUUID.uuidString]
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out?.durationSeconds == 0)
        #expect(out?.sampleRate == 16000)
        #expect(out?.channels == 1)
        #expect(out?.schemaVersion == 1)
        #expect(abs((out?.recordedAt.timeIntervalSinceNow ?? 999)) < 5)
    }

    // MARK: 8-9. recordedAt: tolerate real Date, prefer epoch Double

    @Test("recordedAt supplied as a real Date object decodes")
    func recordedAtTolerateRealDate() {
        let dict: [String: Any] = ["captureId": fixedUUID.uuidString, "recordedAt": fixedDate]
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out?.recordedAt == fixedDate)
    }

    @Test("recordedAt epoch Double preferred")
    func recordedAtEpochPreferred() {
        let dict: [String: Any] = ["captureId": fixedUUID.uuidString, "recordedAt": 1_700_000_000.0]
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out?.recordedAt == Date(timeIntervalSince1970: 1_700_000_000))
    }

    // MARK: 10. Codable sidecar round-trip (on-disk path)

    @Test("Codable JSON sidecar round-trips equal")
    func codableSidecarRoundTrip() throws {
        let original = WatchCaptureMetadata(
            captureId: fixedUUID, channel: .meeting, recordedAt: fixedDate, durationSeconds: 7.0)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let data = try enc.encode(original)
        let decoded = try dec.decode(WatchCaptureMetadata.self, from: data)
        #expect(decoded == original)
    }

    // MARK: 11. forward-compat (future schema + unknown key tolerated)

    @Test("future schemaVersion + unknown extra key still decodes; captureId intact")
    func futureSchemaToleratedOnDecode() {
        let dict: [String: Any] = [
            "captureId": fixedUUID.uuidString,
            "schemaVersion": 99,
            "futureField": 42
        ]
        let out = WatchCaptureMetadata(metadata: dict)
        #expect(out?.schemaVersion == 99)
        #expect(out?.captureId == fixedUUID)
    }
}
