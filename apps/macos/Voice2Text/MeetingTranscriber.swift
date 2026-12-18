import Foundation

@Observable
class MeetingTranscriber {
    var progress: Double = 0  // 0.0 to 1.0
    var currentChunkIndex: Int = 0
    var totalChunks: Int = 0
    var isTranscribing = false
    var errorMessage: String?

    private let maxConcurrent = 4

    /// Transcribe a meeting recording using chunked parallel ASR
    /// Accepts any audio file format supported by AVAudioFile (CAF/AAC, WAV, etc.)
    func transcribe(
        fileURL: URL,
        chunks: [(startTime: TimeInterval, endTime: TimeInterval)],
        recorder: MeetingRecorder
    ) async throws -> [TranscriptSegment] {
        guard !chunks.isEmpty else { return [] }

        await MainActor.run {
            self.isTranscribing = true
            self.totalChunks = chunks.count
            self.currentChunkIndex = 0
            self.progress = 0
            self.errorMessage = nil
        }

        do {
            // Extract WAV data for each chunk (reads from CAF/WAV, outputs WAV for ASR)
            var chunkDataPairs: [(index: Int, data: Data, start: TimeInterval, end: TimeInterval)] = []
            for (i, chunk) in chunks.enumerated() {
                let wavData = try recorder.extractChunkWAV(from: fileURL, startTime: chunk.startTime, endTime: chunk.endTime)
                chunkDataPairs.append((index: i, data: wavData, start: chunk.startTime, end: chunk.endTime))
            }

            // Parallel transcription with concurrency limit using actor for thread safety
            let collector = ResultCollector()

            try await withThrowingTaskGroup(of: (Int, String).self) { group in
                var pending = chunkDataPairs.makeIterator()

                // Start initial batch
                for _ in 0..<min(maxConcurrent, chunkDataPairs.count) {
                    if let item = pending.next() {
                        group.addTask {
                            let text = try await self.transcribeChunk(item.data, retries: 2)
                            return (item.index, text)
                        }
                    }
                }

                // Process results and enqueue more
                for try await (index, text) in group {
                    let count = await collector.add(index: index, text: text)

                    await MainActor.run {
                        self.currentChunkIndex = count
                        self.progress = Double(count) / Double(self.totalChunks)
                    }

                    // Enqueue next chunk
                    if let item = pending.next() {
                        group.addTask {
                            let text = try await self.transcribeChunk(item.data, retries: 2)
                            return (item.index, text)
                        }
                    }
                }
            }

            let results = await collector.results

            // Build ordered segments
            var segments: [TranscriptSegment] = []
            for pair in chunkDataPairs {
                if let text = results[pair.index], !text.isEmpty {
                    segments.append(TranscriptSegment(
                        index: pair.index,
                        startTime: pair.start,
                        endTime: pair.end,
                        text: text
                    ))
                }
            }

            await MainActor.run {
                self.progress = 1.0
                self.isTranscribing = false
            }
            return segments
        } catch {
            await MainActor.run { self.isTranscribing = false }
            throw error
        }
    }

    /// Transcribe a single chunk with retry logic
    private func transcribeChunk(_ wavData: Data, retries: Int) async throws -> String {
        var lastError: Error?

        for attempt in 0...retries {
            do {
                let text = try await ASRService.transcribe(audioData: wavData, context: HotwordStore.injectionContext())
                return text
            } catch {
                lastError = error
                if attempt < retries {
                    try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 1_000_000_000)
                }
            }
        }

        throw lastError ?? ASRService.ASRError.invalidResponse
    }
}

/// Thread-safe result collector using actor
private actor ResultCollector {
    var results: [Int: String] = [:]
    var count = 0

    func add(index: Int, text: String) -> Int {
        results[index] = text
        count += 1
        return count
    }
}
