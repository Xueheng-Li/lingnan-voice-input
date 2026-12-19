# 🎙️ Lingnan Voice Input

[中文文档](README.md)

A voice dictation and meeting transcription app primarily built for Apple Silicon (M-series) Macs, powered by **Qwen3-ASR** and on-device **CoreML Silero VAD**, featuring macOS menu bar dictation, meeting recording, and a local offline MLX inference server (the repository also includes source code for an iOS app, custom voice keyboard extension, and Apple Watch companion).

On Mac, transcription runs locally on Apple Silicon via MLX, while remaining compatible with any OpenAI-compatible `/v1/audio/transcriptions` endpoint and any OpenAI-compatible LLM for optional text polishing and meeting summarization.

The [Windows & Linux desktop client](docs/windows-and-linux.md) supports dictation with a local or remote transcription service.

> **Note**: The iPhone input app has not been updated in a long time; we recommend using the Mac version first.

---

## 💻 System & Hardware Requirements

Choose a mode that suits your device. We recommend **local offline MLX recognition** on Apple Silicon Macs. On Windows and Linux, you can run recognition locally on a dedicated GPU or CPU. If memory is limited or you already have a transcription server, use a **remote ASR endpoint**.

> Note: Memory and disk figures marked as *estimated* or *recommended* below are based on model size and typical workload headroom rather than benchmarked hard minimums on low-spec hardware.

### macOS

| Dimension | Local Offline MLX ASR (Recommended) | Remote ASR Endpoint |
| --- | --- | --- |
| **Chip** | **Minimum / Recommended**: Apple Silicon (M1 or later, since MLX does not support Intel Macs) | **Minimum**: Apple Silicon (verified primary target); Intel Macs can theoretically run as a thin client, though untested<br>**Recommended**: Apple Silicon (M1 or later) |
| **OS Version** | **Minimum**: macOS 14.0 (Sonoma)<br>**Recommended**: macOS 15.0+ (single-API system + microphone meeting capture) | **Minimum**: macOS 14.0 (Sonoma)<br>**Recommended**: macOS 15.0+ |
| **Memory** | **Minimum**: 8 GB unified memory (*estimated*, for light trial only; multitasking may be tight)<br>**Recommended**: 16 GB+ unified memory (*estimated* 24 GB+ if also running optional local speaker diarization) | **Minimum**: 8 GB (*estimated*, client app + bundled CoreML Silero VAD only)<br>**Recommended**: 16 GB (comfortable headroom alongside daily apps) |
| **Free Disk Space (Runtime)** | **Minimum**: ~4 GB+ (*estimated*, including ~2.3 GB model weights and Python packages)<br>**Recommended**: 10 GB+ (*estimated*, leaving headroom for caches and meeting recordings) | **Minimum**: ~500 MB+ (*estimated*; client app + ~1.2 MB bundled Silero VAD)<br>**Recommended**: 2 GB+ (*estimated*, for local meeting recordings and transcripts) |
| **Runtime Software** | Python 3.11+ and `mlx-audio[stt]` (~2.3 GB model downloaded on first run) | No Python required; only a reachable OpenAI-compatible ASR endpoint |

- **macOS app** — Build from source once on your Mac. You won’t need Xcode for everyday use. **Building from source** additionally requires Xcode 16+, XcodeGen (`brew install xcodegen`), and ~15–30 GB of extra free disk space (*estimated*, for Xcode and build caches).
- **Mobile Note (Optional)**: The iOS app requires **iOS 17.0+** and the Apple Watch companion requires **watchOS 10.0+**. Because mobile devices do not run local LLM/ASR inference on device, they connect to a LAN Mac running the MLX service or a self-hosted HTTPS ASR server. Deploying to a physical device requires Xcode signing on a Mac (simulator builds also require the matching iOS / watchOS Simulator Runtimes in Xcode).

### Windows & Linux

| Dimension | Local GPU ASR | Local CPU ASR | Remote ASR Endpoint |
| --- | --- | --- | --- |
| **Hardware** | Dedicated CUDA or ROCm GPU with 8 GB VRAM | 4 or more CPU cores | No dedicated GPU required |
| **OS Version** | Windows 11 or Linux with compatible GPU drivers | Windows 11 or Linux | Windows 11 or Linux |
| **Memory** | 16 GB+ | 8 GB+ | 8 GB+ |
| **Free Disk Space (Runtime)** | 15 GB+ | 4 GB+ | 500 MB+ |
| **Runtime Software** | Python, PyTorch and Transformers (Qwen3-ASR 1.7B) | Python and sherpa-onnx (Qwen3-ASR 0.6B INT8) | OpenAI-compatible HTTPS transcription endpoint. No Python required. |

- **Windows & Linux desktop client** — Supports x64 and ARM64. If your release offers a matching portable package, download it and verify it before extracting it. You can also build from source. See the [installation guide (in Chinese)](docs/windows-and-linux.md). The hardware and storage recommendations are estimates. For local recognition, check that the [local ASR service](services/local-asr/README.md) dependencies support your OS and architecture.

---

## 🤖 One-Click Deployment with Your AI Agent (Recommended)

If you prefer not to configure Xcode, Python, and local inference services manually, paste the prompt below directly into your coding agent (**Claude Code**, **Codex**, **Cursor**, **Hermes**, etc.). The agent will ask about your system and transcription service before installing and testing the app.

```text
Please configure, build, and verify the open-source project Lingnan Voice Input (https://github.com/Xueheng-Li/lingnan-voice-input.git).

Before installing dependencies or changing my system, ask me one concise set of questions to confirm the following options for my platform:
1. Deployment target: Windows 11, Linux (Debian / Ubuntu, Fedora) or macOS? Confirm OS and architecture. On Mac, build the macOS dictation app only (recommended, with local Apple Silicon MLX ASR), or also build the iOS / watchOS apps (simulator or physical device)?
2. ASR backend:
   - Option A (default for Apple Silicon Mac): deploy the local offline MLX server (Qwen3-ASR-1.7B-8bit on http://127.0.0.1:19527; first run downloads ~2.3 GB);
   - Option B: connect to an existing OpenAI-compatible ASR service. Ask for the base URL. Windows and Linux require HTTPS for remote services.
   - Option C (Windows / Linux): run Qwen3-ASR 0.6B INT8 on a CPU or Qwen3-ASR-1.7B on a compatible GPU.
3. Optional Mac add-ons: do I want to configure an OpenAI-compatible LLM for polishing and meeting summaries (if yes, ask for base_url, model, api_key), and do I need the optional local speaker diarization service (services/diarization)?

For Windows or Linux, follow docs/windows-and-linux.md and skip the Apple steps. Verify a matching package against SHA256SUMS.txt from the same release before extracting it. Stop on a checksum mismatch. If no compatible package is available, reuse or obtain the matching source and build the client. For local ASR, follow services/local-asr/README.md. For remote ASR, tell me where audio and hotwords will go and let me enter the token in settings or set ASR_API_KEY.

Report --self-check, --list-devices and service checks separately. Only transcribe a WAV I approve for this service. Explain microphone access, Linux accessibility, both Wayland permissions and the default clipboard behavior. Tell me how to launch, update and try the app. Flag any shortcut or text insertion behavior you could not verify.

On macOS, execute all steps automatically and handle missing prerequisites (Homebrew, xcodegen, Python 3.11+, ffmpeg):
1. Clone the repository (for example to ~/lingnan-voice-input) and verify macOS, Xcode CLI tools, and xcodegen.
2. If I chose local MLX ASR:
   - Prepare a Python 3.11+ environment, install services/local-asr/requirements.txt and "mlx-audio[stt]";
   - Start the service with ./start.sh, wait for model load, and verify curl http://127.0.0.1:19527/v1/models returns HTTP 200;
   - Record the Python path and service directory for LINGNAN_ASR_PYTHON and LINGNAN_ASR_DIR.
3. If I provided a custom ASR URL, Bearer Token, or LLM credentials:
   - Create ~/.config/lingnan-voice-input/env from .env.example (never commit real secrets to Git).
4. Build the macOS app (apps/macos/):
   - Run xcodegen generate;
   - Build Release if an Apple Development certificate is available and copy Voice2Text.app to /Applications/, or build with ad-hoc signing otherwise.
5. If I chose iOS (apps/ios/):
   - Run xcodegen generate and verify an iOS Simulator build; for physical devices, help replace com.example.lingnanvoice with my own bundle ID prefix and remind me to select my Apple Developer Team in Xcode.
6. Run final automated verification and report results:
   - Confirm ASR /v1/models responds with HTTP 200 and a valid model ID;
   - In services/local-asr, install the test dependencies from requirements-test.txt and run python -m pytest tests/ -v -m "not slow".
   - Confirm macOS (and selected iOS) builds exit with code 0;
   - Launch the macOS app if installed and list the exact macOS permissions I need to toggle manually (Privacy & Security > Accessibility and Microphone, plus Screen Recording for system audio).
```

---

## ✨ Key Features

- **macOS Menu Bar Dictation (`apps/macos`)**: Hold Left `Option` (0.35s) to speak and release to insert text at the cursor, or cancel anytime with `Esc`. Includes Standard, Realtime, and Hybrid near-realtime provisional typing modes, caret-tracking indicator, floating level capsule, Secure Input / target-switch protection, rule-based local disfluency removal, custom hotword biasing, and dual-stream meeting recording via `ScreenCaptureKit`.
- **iOS, Custom Keyboard & Apple Watch (`apps/ios`)**: 5-tab SwiftUI app (Dictation, Todos, Meetings, Voice Memos, Settings, plus Thought Diary), a system-wide custom voice keyboard extension backed by App Group + Darwin Notification IPC, crash-recoverable meeting recording, and an Apple Watch companion app with chunked `WatchConnectivity` transfer.
- **Windows & Linux Dictation (`apps/desktop`)** — Press `Ctrl+Shift+R` to start dictating and press it again to stop. The client tries to insert the text at the cursor. If it can’t confirm insertion, review the dictation card before copying. Edit hotwords or turn on filler and stutter removal from the tray.
- **Shared CoreML Silero VAD (`shared/vad`)**: Precompiled FLOAT32 CoreML Silero VAD 6.2.3 model and streaming Swift segmentation pipeline shared between macOS and iOS with zero runtime downloads.
- **Local MLX ASR & Optional Diarization (`services/`)**: FastAPI + `mlx-audio` Qwen3-ASR server (`:19527`) with runaway-decode protection and hotword context injection, plus an optional transcribe-then-align speaker diarization service (`:19528`). The same [local ASR service](services/local-asr/README.md) can run on a CPU or compatible GPU on Windows and Linux.

---

## 🏗️ Architecture

The diagram shows the Apple apps.

```text
+----------------------------------+    +------------------------------------+
| macOS App (apps/macos)           |    | iOS / Keyboard / Watch (apps/ios)  |
| - CGEventTap global hotkey       |    | - SwiftUI 5-Tab + Keyboard IPC     |
| - AVAudioEngine + ScreenCapture  |    | - WatchConnectivity audio transfer |
| - CaretLocator + status capsule  |    | - Meetings / Voice Memos / Todos   |
+-----------------+----------------+    +------------------+-----------------+
                  |                                        |
                  +-------------------+--------------------+
                                      | Shared CoreML Silero VAD (shared/vad)
                                      v
                 WAV 16kHz Mono + optional hotword context (HTTP / HTTPS)
                                      |
          +---------------------------+---------------------------+
          v                                                       v
+----------------------------------+            +----------------------------------+
| Local MLX ASR (127.0.0.1:19527)  |            | Optional Services                |
| or any OpenAI-compatible ASR     |            | - OpenAI-compatible LLM          |
| - /v1/audio/transcriptions       |            | - Diarization (:19528)           |
| - /v1/models / /v1/jobs          |            +----------------------------------+
+----------------------------------+
```

The Windows and Linux client uses energy-based segmentation or an optional Silero ONNX model and sends 16 kHz mono WAV audio over the same HTTP API.

---

## 📂 Repository Layout

```text
lingnan-voice-input/
├── README.md                           # Chinese README (with AI Agent deployment prompt)
├── README_EN.md                        # English README
├── LICENSE                             # MIT License
├── .gitignore
├── .env.example                        # Apple app configuration example
├── apps/
│   ├── desktop/                        # Windows / Linux desktop dictation client (Rust)
│   ├── macos/                          # macOS menu bar app & unit tests (XcodeGen)
│   └── ios/                            # iOS app, Keyboard extension, Watch app & tests
├── shared/
│   └── vad/                            # Shared CoreML Silero VAD sources, model & converter
├── services/
│   ├── local-asr/                      # Local ASR (:19527)
│   └── diarization/                    # Optional speaker diarization service (:19528)
└── docs/
    ├── architecture.md                 # Architecture, VAD, hybrid mode & reliability
    ├── asr-service.md                  # Local MLX & remote vLLM ASR setup
    ├── diarization-service.md          # Optional speaker diarization setup
    ├── windows-and-linux.md            # Windows & Linux desktop dictation setup
    └── ios-and-watch.md                # iOS, Keyboard & Apple Watch signing/build guide
```

---

## 🚀 Manual Quick Start

For Windows or Linux, see the [desktop setup guide](docs/windows-and-linux.md). The four steps below cover the Mac and Apple mobile apps.

### 1. Start the Local MLX ASR Service (Apple Silicon)

```bash
git clone https://github.com/Xueheng-Li/lingnan-voice-input.git
cd lingnan-voice-input/services/local-asr

pip install -r requirements.txt
pip install "mlx-audio[stt]"
./start.sh

curl http://127.0.0.1:19527/v1/models
```

For remote vLLM or authenticated HTTPS reverse-proxy setups, see [docs/asr-service.md](docs/asr-service.md).

### 2. Build the macOS App

Requires macOS 14+, Xcode 16+, and `brew install xcodegen`:

```bash
cd apps/macos
xcodegen generate

# Signed Release build (with your Apple Development certificate)
xcodebuild -project Voice2Text.xcodeproj -scheme Voice2Text -configuration Release build

# Or ad-hoc Debug build without a certificate
xcodebuild -project Voice2Text.xcodeproj -scheme Voice2Text -configuration Debug \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build
```

Copy `Voice2Text.app` to `/Applications`, launch it, and grant **Accessibility** and **Microphone** permissions in **System Settings > Privacy & Security**.

### 3. Optional LLM Setup

Copy `.env.example` to `~/.config/lingnan-voice-input/env` (or use the in-app LLM Settings window) to configure any OpenAI-compatible Chat Completions endpoint for polishing and meeting summaries.

### 4. Build the iOS & watchOS Apps (Optional)

```bash
cd apps/ios
xcodegen generate
xcodebuild -project Voice2TextiOS.xcodeproj -scheme Voice2TextiOS \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' build
```

Before deploying to a physical iPhone or Apple Watch, replace `com.example.lingnanvoice` with your own reverse-domain prefix and configure signing in Xcode. See [docs/ios-and-watch.md](docs/ios-and-watch.md).

### Windows / Linux Desktop Dictation

Follow the [setup guide (in Chinese)](docs/windows-and-linux.md) to download or build the Windows & Linux desktop client. Portable packages include the client only. Start the [local ASR service](services/local-asr/README.md) separately or open **ASR 服务地址设置…** in the tray and enter your HTTPS base URL and model ID. The selected service receives your audio and any enabled hotwords.

Allow microphone access, place the cursor in a text field and press `Ctrl+Shift+R` to start and stop dictation. Automatic insertion on Linux requires accessibility support (AT-SPI). On Wayland, grant global shortcut and keyboard access separately. Use the shortcut assigned by your desktop.

The client copies the full text by default. If a dictation card appears, check what’s already in the text field before pasting.

## 🧪 Tests

See the [desktop tests](apps/desktop/README.md#开发与测试) and [offline ASR tests](services/local-asr/README.md#离线测试).

---

## 📄 License

Released under the [MIT License](LICENSE) — Copyright (c) 2026 Xueheng Li.
Bundled CoreML Silero VAD model is derived from [Silero VAD](https://github.com/snakers4/silero-vad) (MIT License).
