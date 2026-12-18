import Testing
import Foundation
@testable import Voice2TextiOS

@Suite("WatchWAVCodec round-trip + slicing math")
struct WatchWAVCodecTests {

    private func ramp(_ n: Int) -> [Int16] { (0..<n).map { Int16(truncatingIfNeeded: $0) } }

    private func u16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | (Int(b[o + 1]) << 8) }
    private func u32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) | (Int(b[o + 1]) << 8) | (Int(b[o + 2]) << 16) | (Int(b[o + 3]) << 24)
    }
    private func ascii(_ b: [UInt8], _ lo: Int, _ hi: Int) -> String {
        String(bytes: b[lo..<hi], encoding: .ascii) ?? ""
    }

    // MARK: 1-2. byte-exact round-trip

    @Test("round-trip preserves samples + format")
    func roundTripByteExact() {
        let s = ramp(1000)
        let out = parsePCM16WAV(pcm16WAV(samples: s[...]))
        #expect(out?.samples == s)
        #expect(out?.sampleRate == 16000)
        #expect(out?.channels == 1)
    }

    @Test("round-trip preserves negative + extreme Int16 values")
    func roundTripNegativeAndExtremes() {
        let s: [Int16] = [Int16.min, -1, 0, 1, Int16.max, -32768, 32767]
        let out = parsePCM16WAV(pcm16WAV(samples: s[...]))
        #expect(out?.samples == s)
    }

    // MARK: 3. canonical header layout

    @Test("encoded header is canonical RIFF/WAVE/fmt/data PCM16 mono 16k")
    func headerLayoutCanonical() {
        let bytes = [UInt8](pcm16WAV(samples: ramp(4)[...]))   // 8 data bytes
        #expect(ascii(bytes, 0, 4) == "RIFF")
        #expect(ascii(bytes, 8, 12) == "WAVE")
        #expect(ascii(bytes, 12, 16) == "fmt ")
        #expect(u32(bytes, 16) == 16)
        #expect(u16(bytes, 20) == 1)        // PCM
        #expect(u16(bytes, 22) == 1)        // mono
        #expect(u32(bytes, 24) == 16000)    // sr
        #expect(u16(bytes, 34) == 16)       // bits
        #expect(ascii(bytes, 36, 40) == "data")
        #expect(u32(bytes, 40) == 8)        // dataSize
        #expect(bytes.count == 44 + 8)
    }

    // MARK: 4. duration from sample count

    @Test("duration = samples / 16000")
    func durationFromSampleCount() {
        let expected: [Double] = [1.0, 30.0, 65.0]
        for (i, n) in [16000, 480000, 1040000].enumerated() {
            let out = parsePCM16WAV(pcm16WAV(samples: ramp(n)[...]))!
            #expect(Double(out.samples.count) / 16000.0 == expected[i])
        }
    }

    // MARK: 5-8. window slicing math (mirrors production)

    private func windowCount(totalSamples: Int) -> Int {
        let win = 30 * 16000
        guard totalSamples > 0 else { return 0 }
        return (totalSamples + win - 1) / win
    }
    private func windowTS(_ i: Int, durationSec: Double) -> (Double, Double) {
        (Double(i) * 30, min(Double(i + 1) * 30, durationSec))
    }

    @Test("65s → 3 windows; last is 5s; timestamps (0,30)(30,60)(60,65)")
    func windowSlicing_65s_3windows() {
        let win = 30 * 16000
        let total = 16000 * 65
        #expect(windowCount(totalSamples: total) == 3)
        #expect(total - 2 * win == 5 * 16000)
        #expect(windowTS(0, durationSec: 65) == (0, 30))
        #expect(windowTS(1, durationSec: 65) == (30, 60))
        #expect(windowTS(2, durationSec: 65) == (60, 65))
    }

    @Test("25s → 1 window; ts (0,25) clamped to duration")
    func windowSlicing_25s_1window() {
        let total = 16000 * 25
        #expect(windowCount(totalSamples: total) == 1)
        #expect(windowTS(0, durationSec: 25) == (0, 25))
    }

    @Test("exactly 30s → 1 window (boundary, NOT 2); ts (0,30)")
    func windowSlicing_exact30s_1window() {
        let total = 30 * 16000
        #expect(windowCount(totalSamples: total) == 1)
        #expect(windowTS(0, durationSec: 30) == (0, 30))
    }

    @Test("60s → 2 windows; ts (0,30)(30,60)")
    func windowSlicing_60s_2windows() {
        let total = 60 * 16000
        #expect(windowCount(totalSamples: total) == 2)
        #expect(windowTS(0, durationSec: 60) == (0, 30))
        #expect(windowTS(1, durationSec: 60) == (30, 60))
    }

    // MARK: 9-11. defensive parse rejects

    @Test("parse rejects too-short (4 bytes) → nil")
    func parseRejectsTooShort() {
        #expect(parsePCM16WAV(Data([0x52, 0x49, 0x46, 0x46])) == nil)
    }

    @Test("parse rejects 44 bytes of zeros (non-RIFF) → nil")
    func parseRejectsNonRIFF() {
        #expect(parsePCM16WAV(Data(repeating: 0, count: 44)) == nil)
    }

    @Test("parse rejects empty → nil")
    func parseRejectsEmpty() {
        #expect(parsePCM16WAV(Data()) == nil)
    }

    // MARK: 12. salvage truncated data tail

    @Test("parse salvages a truncated data tail using on-disk byte count")
    func parseSalvagesTruncatedData() {
        let wav = pcm16WAV(samples: ramp(1000)[...])     // 2000 data bytes
        let truncated = wav.prefix(wav.count - 400)       // drop 200 samples
        let out = parsePCM16WAV(Data(truncated))
        #expect(out != nil)
        #expect(out?.samples.count == 800)
    }

    // MARK: 13. chunk walk past unknown chunk

    @Test("parse walks past a LIST chunk between fmt and data")
    func parseWalksExtraChunks() {
        // Hand-craft: RIFF/WAVE, fmt(16), LIST(4 bytes word-aligned), data(4 bytes = 2 samples).
        var b = [UInt8]()
        func a32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
        func a16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
        func s(_ str: String) { b.append(contentsOf: str.utf8) }

        let fmtSize: UInt32 = 16
        let listBody: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD]   // 4 bytes (word-aligned)
        let dataSamples: [Int16] = [100, -200]
        var pcm = [UInt8]()
        for v in dataSamples { withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) } }

        let dataSize = UInt32(pcm.count)
        // riff size: 4 (WAVE) + (8+16) fmt + (8+4) LIST + (8+pcm) data
        let riffSize = UInt32(4 + (8 + 16) + (8 + 4) + (8 + pcm.count))
        s("RIFF"); a32(riffSize); s("WAVE")
        s("fmt "); a32(fmtSize); a16(1); a16(1); a32(16000); a32(32000); a16(2); a16(16)
        s("LIST"); a32(4); b.append(contentsOf: listBody)
        s("data"); a32(dataSize); b.append(contentsOf: pcm)

        let out = parsePCM16WAV(Data(b))
        #expect(out?.samples == dataSamples)
        #expect(out?.sampleRate == 16000)
    }

    // MARK: 14. reject non-PCM16

    @Test("parse rejects 8-bit (bits != 16) → nil")
    func parseRejectsNonPCM16() {
        // Build a normal wav then patch bits@34 to 8.
        var bytes = [UInt8](pcm16WAV(samples: ramp(10)[...]))
        bytes[34] = 8; bytes[35] = 0
        #expect(parsePCM16WAV(Data(bytes)) == nil)
    }
}
