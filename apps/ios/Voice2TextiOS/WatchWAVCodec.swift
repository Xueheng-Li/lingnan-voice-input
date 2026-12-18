import Foundation

/// R6 — Watch meeting-channel ingest WAV codec (pure Foundation; iOS-safe).
///
/// Two free functions used by `WatchAudioIngestor` (and unit tests):
///   - `pcm16WAV(samples:sampleRate:)` wraps raw little-endian Int16 PCM samples
///     in a canonical 16k/mono/16-bit RIFF WAV. Its header layout is byte-identical
///     to `MeetingRecorder.createWAVHeader` (verified MeetingRecorder.swift:510) —
///     we intentionally do NOT refactor MeetingRecorder to use this (zero-regression
///     rule); the two header builders are deliberately parallel.
///   - `parsePCM16WAV(_:)` decodes a canonical RIFF/WAVE PCM16 file by walking chunks
///     (so non-44-byte headers with extra chunks still parse) and clamps the data
///     length to the actual byte count (salvages truncated tails).

/// Parsed PCM payload of a RIFF/WAVE PCM16 file.
struct PCM16WAV {
    let sampleRate: Int      // expected 16000
    let channels: Int        // expected 1
    let samples: [Int16]     // little-endian decoded, length = frame count (mono)
}

/// Wrap raw little-endian Int16 PCM samples in a canonical 16k/mono/16-bit RIFF WAV.
/// Accepts an `ArraySlice<Int16>` so window extraction is zero-copy at the call site.
func pcm16WAV(samples: ArraySlice<Int16>, sampleRate: UInt32 = 16_000) -> Data {
    var pcm = Data(capacity: samples.count * 2)
    for s in samples {
        var le = s.littleEndian
        pcm.append(Data(bytes: &le, count: 2))
    }

    let dataSize = pcm.count
    let channels: UInt16 = 1
    let bits: UInt16 = 16
    let byteRate = sampleRate * UInt32(channels) * UInt32(bits / 8)
    let blockAlign = channels * (bits / 8)

    var h = Data()
    func a32(_ v: UInt32) { h.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }
    func a16(_ v: UInt16) { h.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) }) }

    h.append(contentsOf: "RIFF".utf8); a32(UInt32(36 + dataSize)); h.append(contentsOf: "WAVE".utf8)
    h.append(contentsOf: "fmt ".utf8); a32(16); a16(1); a16(channels); a32(sampleRate)
    a32(byteRate); a16(blockAlign); a16(bits)
    h.append(contentsOf: "data".utf8); a32(UInt32(dataSize))
    h.append(pcm)
    return h
}

/// Returns nil if not a parseable PCM16 RIFF/WAVE. Walks chunks to find `fmt ` + `data`
/// so a non-44-byte header (extra chunks) still works.
func parsePCM16WAV(_ data: Data) -> PCM16WAV? {
    guard data.count >= 44,
          data[data.startIndex ..< data.startIndex + 4].elementsEqual("RIFF".utf8),
          data[data.startIndex + 8 ..< data.startIndex + 12].elementsEqual("WAVE".utf8) else { return nil }

    // Work against a contiguous, zero-based copy so indexing math is simple regardless
    // of the incoming Data's startIndex.
    let bytes = [UInt8](data)
    func u16(_ o: Int) -> Int { Int(bytes[o]) | (Int(bytes[o + 1]) << 8) }
    func u32(_ o: Int) -> Int {
        Int(bytes[o]) | (Int(bytes[o + 1]) << 8) | (Int(bytes[o + 2]) << 16) | (Int(bytes[o + 3]) << 24)
    }

    var sr = 16000, ch = 1, bits = 16
    var dataStart = -1, dataLen = 0
    var p = 12
    while p + 8 <= bytes.count {
        let id = bytes[p ..< p + 4]
        let sz = u32(p + 4)
        let body = p + 8
        if id.elementsEqual("fmt ".utf8), body + 16 <= bytes.count {
            ch   = u16(body + 2)
            sr   = u32(body + 4)
            bits = u16(body + 14)
        } else if id.elementsEqual("data".utf8) {
            dataStart = body
            dataLen = min(sz, bytes.count - body)   // clamp to actual bytes (salvage truncated)
            break
        }
        p = body + sz + (sz & 1)                    // chunks are word-aligned
    }
    guard bits == 16, dataStart >= 0, dataLen >= 2 else { return nil }

    let frameCount = dataLen / 2
    var samples = [Int16](repeating: 0, count: frameCount)
    for i in 0..<frameCount {
        let lo = Int(bytes[dataStart + i * 2])
        let hi = Int(bytes[dataStart + i * 2 + 1])
        samples[i] = Int16(bitPattern: UInt16(lo | (hi << 8)))
    }
    return PCM16WAV(sampleRate: sr, channels: ch, samples: samples)
}
