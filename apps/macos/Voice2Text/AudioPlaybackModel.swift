import AVFoundation
import Observation

/// Main-thread-isolated `AVAudioPlayer` wrapper for meeting detail playback. Best-effort load
/// (crash-truncated CAF files may be undecodable → `.unavailable` disabled state, never a crash).
/// Single global active player is enforced by the owner (detail view) tearing it down on window
/// close / detail switch / delete. A 0.05s ticker runs only while playing and publishes
/// `currentTime` for the transcript active-segment highlight.
@MainActor
@Observable
final class AudioPlaybackModel {

    enum LoadState: Equatable {
        case none
        case ready
        case unavailable(String)
    }

    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var rate: Float = 1.0
    private(set) var loadState: LoadState = .none

    /// Available playback speeds, cycled by `cycleRate()`.
    static let rateOptions: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var ticker: Timer?

    var isAvailable: Bool { loadState == .ready }

    /// Best-effort load. nil URL or undecodable file → `.unavailable` (UI shows a fallback card).
    func load(url: URL?) {
        teardown()
        guard let url else {
            loadState = .unavailable("无音频文件")
            return
        }
        guard let p = try? AVAudioPlayer(contentsOf: url), p.duration > 0 else {
            loadState = .unavailable("音频已损坏或无法播放")
            return
        }
        p.enableRate = true
        p.prepareToPlay()
        player = p
        duration = p.duration
        currentTime = 0
        loadState = .ready
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard loadState == .ready, let p = player else { return }
        // Restart from the beginning if we're sitting at the end.
        if p.currentTime >= duration - 0.05 { p.currentTime = 0; currentTime = 0 }
        p.rate = rate
        p.play()
        isPlaying = true
        startTicker()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        stopTicker()
        syncTime()
    }

    /// Absolute-second seek (shared by slider + tap-to-seek). Clamps to [0, duration]. Does not
    /// auto-start playback.
    func seek(to t: TimeInterval) {
        guard let p = player else { return }
        let clamped = min(max(t, 0), max(duration, 0))
        p.currentTime = clamped
        currentTime = clamped
    }

    /// Tap-to-seek + play: jump to the segment start and start playing (explicit "play this" intent).
    func seekAndPlay(to t: TimeInterval) {
        guard loadState == .ready else { return }
        seek(to: t)
        if !isPlaying { play() }
    }

    func skip(_ delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    func setRate(_ r: Float) {
        rate = r
        if isPlaying { player?.rate = r }
    }

    func cycleRate() {
        let opts = Self.rateOptions
        let idx = opts.firstIndex(of: rate) ?? 1
        setRate(opts[(idx + 1) % opts.count])
    }

    /// Stop + release. Call on window close / detail switch / delete so no background audio bleeds
    /// into a new recording and the audio file handle is released.
    func teardown() {
        stopTicker()
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        rate = 1.0
        loadState = .none
    }

    private func startTicker() {
        stopTicker()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        guard let p = player else { return }
        currentTime = p.currentTime
        if !p.isPlaying && isPlaying {  // played through to the end
            isPlaying = false
            stopTicker()
            currentTime = duration
        }
    }

    private func syncTime() {
        if let p = player { currentTime = p.currentTime }
    }
}
