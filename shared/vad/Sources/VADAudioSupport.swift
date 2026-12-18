import AVFoundation
import Foundation

/// 有状态的流式重采样器：任意采样率 mono Float32 → 16 kHz mono Float32。
///
/// 内部持有一个 `AVAudioConverter`，跨 `process` 调用保留滤波器状态与小数相位，
/// 不会在 buffer 边界产生不连续（不要逐 buffer 新建 converter 或做无状态插值）。
/// 输入采样率变化（设备切换 / 引擎重建）时先把旧 converter 的尾巴排空，再按新采样率重建，绝不混率。
///
/// 非线程安全：由调用方在单一串行队列上使用。
final class StreamingResampler16k {
    static let outputSampleRate: Double = 16_000

    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: StreamingResampler16k.outputSampleRate,
        channels: 1, interleaved: false
    )!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private(set) var inputSampleRate: Double = 0

    /// 输入一段 mono 样本，返回本次可输出的 16 kHz 样本（converter 有少量延迟，尾部在 `drain()` 时输出）。
    func process(_ samples: [Float], sampleRate: Double) -> [Float] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        var output: [Float] = []
        if abs(sampleRate - inputSampleRate) > 0.5 {
            output += drain()
            configure(sampleRate: sampleRate)
        }
        guard let converter, let inputFormat else {
            // 已是 16 kHz：直通
            return output + samples
        }
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return output
        }
        inBuffer.frameLength = AVAudioFrameCount(samples.count)
        if let dst = inBuffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: samples.count)
            }
        }
        output += convert(converter, input: inBuffer, endOfStream: false)
        return output
    }

    /// 排空 converter 内部延迟的样本（停止 / 换采样率时调用）。之后 converter 复位，可继续使用。
    func drain() -> [Float] {
        guard let converter else { return [] }
        let tail = convert(converter, input: nil, endOfStream: true)
        converter.reset()
        return tail
    }

    func reset() {
        converter?.reset()
    }

    private func configure(sampleRate: Double) {
        inputSampleRate = sampleRate
        if abs(sampleRate - Self.outputSampleRate) <= 0.5 {
            converter = nil
            inputFormat = nil
            return
        }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
        inputFormat = format
        converter = format.flatMap { AVAudioConverter(from: $0, to: outputFormat) }
    }

    private func convert(_ converter: AVAudioConverter, input: AVAudioPCMBuffer?, endOfStream: Bool) -> [Float] {
        let inFrames = Double(input?.frameLength ?? 0)
        let ratio = Self.outputSampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(inFrames * ratio + 1024)
        var result: [Float] = []
        var consumed = false

        while true {
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { break }
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if !consumed, let input {
                    consumed = true
                    outStatus.pointee = .haveData
                    return input
                }
                outStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if outBuffer.frameLength > 0, let ptr = outBuffer.floatChannelData?[0] {
                result.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
            }
            // .haveData = 输出缓冲写满、还有数据；其余（inputRanDry / endOfStream / error）结束本次转换
            if status != .haveData || error != nil { break }
        }
        return result
    }
}

enum VADPCM {
    /// [-1, 1] Float → Int16（截断到范围内）。与 livekit 一致按 32767 缩放。
    static func int16(from samples: ArraySlice<Float>) -> [Int16] {
        samples.map { Int16(max(-1, min(1, $0)) * 32767) }
    }

    /// 16 kHz / mono / 16-bit PCM 的 WAV 封装（44 字节 RIFF 头）。
    static func wavData(samples: [Int16], sampleRate: Int = 16_000) -> Data {
        let dataSize = UInt32(samples.count * 2)
        var data = Data(capacity: 44 + Int(dataSize))
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1)                                   // PCM
        u16(1)                                   // mono
        u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * 2))              // byte rate
        u16(2)                                   // block align
        u16(16)                                  // bits per sample
        data.append(contentsOf: Array("data".utf8)); u32(dataSize)
        samples.withUnsafeBytes { raw in
            // Int16 在 Apple 平台均为小端，直接追加
            data.append(contentsOf: raw)
        }
        return data
    }
}

extension VADSegment {
    /// 本段的 16 kHz WAV，可直接交给 ASR。
    var wavData: Data { VADPCM.wavData(samples: samples) }
}
