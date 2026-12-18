import Testing
import Foundation
@testable import Voice2TextiOS

@Suite("WatchWAVDuration salvage math (R2)")
struct WatchWAVDurationTests {

    private func ramp(_ n: Int) -> [Int16] { (0..<n).map { Int16(truncatingIfNeeded: $0) } }

    private func writeTemp(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try data.write(to: url)
        return url
    }

    // MARK: 1. exact finalized duration

    @Test("valid 3s 16k/mono wav → ≈ 3.0")
    func finalizedDurationExact() throws {
        let url = try writeTemp(pcm16WAV(samples: ramp(16000 * 3)[...]))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(abs(wavDurationSeconds(url) - 3.0) < 0.001)
    }

    // MARK: 2. crash-truncated declared size = 0, bytes intact

    @Test("declared data size patched to 0 but PCM intact → still ≈ 3.0 (on-disk wins)")
    func crashTruncatedDeclaredSizeZero() throws {
        var bytes = [UInt8](pcm16WAV(samples: ramp(16000 * 3)[...]))
        // data chunk size field is at offset 40 in the canonical 44-byte header.
        bytes[40] = 0; bytes[41] = 0; bytes[42] = 0; bytes[43] = 0
        let url = try writeTemp(Data(bytes))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(abs(wavDurationSeconds(url) - 3.0) < 0.001)
    }

    // MARK: 3. declared larger than on-disk → uses max, no crash

    @Test("declared size larger than on-disk → finite, no crash (max)")
    func prefersLargerOfDeclaredVsOnDisk() throws {
        var bytes = [UInt8](pcm16WAV(samples: ramp(16000)[...]))   // 1s
        // Inflate declared data size to a huge value.
        bytes[40] = 0xFF; bytes[41] = 0xFF; bytes[42] = 0x00; bytes[43] = 0x00
        let url = try writeTemp(Data(bytes))
        defer { try? FileManager.default.removeItem(at: url) }
        let d = wavDurationSeconds(url)
        #expect(d.isFinite)
        #expect(d > 0)
    }

    // MARK: 4-5. unparseable → 0 (caller biases KEEP)

    @Test("non-RIFF 44 bytes → 0")
    func unparseableReturnsZero() throws {
        let url = try writeTemp(Data(repeating: 0, count: 44))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(wavDurationSeconds(url) == 0)
    }

    @Test("too-short 20-byte file → 0")
    func tooShortFile() throws {
        let url = try writeTemp(Data(repeating: 0x52, count: 20))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(wavDurationSeconds(url) == 0)
    }

    // MARK: 6. fmt sample rate parsed (not hardcoded 16k)

    @Test("fmt sample-rate 8000 reflected in duration")
    func fmtParsedSampleRate() throws {
        // 8s @ 8000 sr/mono/16-bit = 64000 samples = 128000 data bytes.
        var b = [UInt8]()
        func a32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
        func a16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
        func s(_ str: String) { b.append(contentsOf: str.utf8) }
        let sampleCount = 8000 * 8
        let dataBytes = UInt32(sampleCount * 2)
        s("RIFF"); a32(36 + dataBytes); s("WAVE")
        s("fmt "); a32(16); a16(1); a16(1); a32(8000); a32(16000); a16(2); a16(16)
        s("data"); a32(dataBytes)
        b.append(contentsOf: [UInt8](repeating: 0, count: Int(dataBytes)))
        let url = try writeTemp(Data(b))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(abs(wavDurationSeconds(url) - 8.0) < 0.001)
    }
}
