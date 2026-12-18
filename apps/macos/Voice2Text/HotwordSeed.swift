import Foundation

/// Default public hotword seed (generic bilingual technical and academic terms).
///
/// One entry per line, because `HotwordStore.flatten` splits on newline, comma,
/// Chinese comma, or semicolon, while preserving spaces inside multi-word terms
/// such as `Claude Code` or `Model Context Protocol`.
///
/// Seeded into UserDefaults once on first launch; users can edit or clear it in
/// the Hotword Editor window without ever being overwritten.
enum HotwordSeed {
    static let defaultText = """
    Qwen3-ASR
    Silero VAD
    CoreML
    SwiftUI
    AVAudioEngine
    Apple Silicon
    ScreenCaptureKit
    MLX
    vLLM
    FastAPI
    Uvicorn
    OpenAI
    Claude Code
    Codex
    Cursor
    Model Context Protocol
    AI Agent
    GitHub
    Xcode
    Markdown
    WebDAV
    iCloud
    语音识别
    语音转写
    说话人识别
    实时转写
    混合模式
    热词偏置
    会议纪要
    智能体
    """
}
