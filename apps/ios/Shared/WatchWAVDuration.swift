import Foundation

/// R2 — crash-safe WAV duration estimate, lifted out of `WatchOutbox` (`#if os(watchOS)`) into a
/// cross-platform, pure-Foundation free function so it is iOS-unit-testable. Identical bytes, identical
/// math to the prior `WatchOutbox.wavDurationSeconds`. Compiles on iOS + watchOS + keyboard extension
/// (no `WatchConnectivity`/`AVFoundation` import).
///
/// CRASH-MID-RECORD SAFE: called on files that were NEVER finalized — `AVAudioRecorder` was killed
/// before `rec.stop()` back-patched the header, so the declared `data`-chunk size field is stale/zero
/// even though minutes of PCM are on disk after the header. Trusting that field would compute ~0s and
/// DELETE the very recording salvage exists to rescue. So we derive the PCM byte count from the
/// **actual on-disk file size minus the header body offset**, and use the declared `data` size only as
/// a sanity cross-check (taking the larger). Format (sample-rate/channels/bits) is parsed from `fmt `
/// when present, else the recorder's known 16k/mono/16-bit defaults. Returns 0 ONLY when the format is
/// truly unparseable (caller treats 0 as "unknown → keep", never "too short → delete").
func wavDurationSeconds(_ url: URL) -> TimeInterval {
    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 44 else { return 0 }
    let fileSize = data.count
    func u32(_ off: Int) -> UInt32 {
        UInt32(data[off]) | (UInt32(data[off + 1]) << 8) | (UInt32(data[off + 2]) << 16) | (UInt32(data[off + 3]) << 24)
    }
    func u16(_ off: Int) -> UInt16 {
        UInt16(data[off]) | (UInt16(data[off + 1]) << 8)
    }
    // Validate RIFF/WAVE.
    guard data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,   // "RIFF"
          data[8] == 0x57, data[9] == 0x41, data[10] == 0x56, data[11] == 0x45  // "WAVE"
    else { return 0 }

    var sampleRate: Double = 16_000
    var channels = 1
    var bits = 16
    var declaredDataBytes: UInt32 = 0
    var dataBodyOffset: Int? = nil

    var off = 12
    while off + 8 <= data.count {
        let id0 = data[off], id1 = data[off + 1], id2 = data[off + 2], id3 = data[off + 3]
        let size = Int(u32(off + 4))
        let body = off + 8
        if id0 == 0x66, id1 == 0x6D, id2 == 0x74, id3 == 0x20, body + 16 <= data.count {       // "fmt "
            channels = Int(u16(body + 2))
            sampleRate = Double(u32(body + 4))
            bits = Int(u16(body + 14))
        } else if id0 == 0x64, id1 == 0x61, id2 == 0x74, id3 == 0x61 {                          // "data"
            declaredDataBytes = u32(off + 4)   // the chunk's declared size field (stale/0 if crashed)
            dataBodyOffset = body
            break
        }
        off = body + size + (size & 1)   // chunks are word-aligned
    }
    let bytesPerFrame = max(1, channels * (bits / 8))
    guard sampleRate > 0 else { return 0 }

    // Bytes ACTUALLY on disk after the data-chunk body (or after the canonical 44-byte header if the
    // chunk was never written) — these are the real audio bytes for a crash-truncated file.
    let bodyOffset = dataBodyOffset ?? 44
    let onDiskDataBytes = max(0, fileSize - bodyOffset)
    // Prefer whichever is larger: a finalized WAV's declared size equals on-disk; a crashed WAV's
    // declared size is 0/stale, so on-disk wins. This never under-counts real audio.
    let dataBytes = max(Int(declaredDataBytes), onDiskDataBytes)
    return Double(dataBytes) / (Double(bytesPerFrame) * sampleRate)
}
