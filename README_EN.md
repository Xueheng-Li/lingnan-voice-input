# 🎙️ Lingnan Voice Input

[中文文档](README.md)

Offline dictation for **Apple Silicon Macs, Windows and Linux**. Place the cursor in a text field and speak. All three platforms can run **Qwen3-ASR** locally or connect to an OpenAI-compatible `/v1/audio/transcriptions` endpoint.

All three platforms support dual-stream meeting recording and AI meeting minutes. The Mac app includes **CoreML Silero VAD**. The [Windows and Linux client](docs/windows-and-linux.md) uses energy-based segmentation or an optional local Silero ONNX model.

For everyday use, download an official desktop package from [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases). Follow the [quick start](#install-from-github-releases-recommended) to install the client and configure speech recognition.

> This repository also includes the iOS app, custom voice keyboard and Apple Watch companion sources. The iPhone input app has not been updated in some time.

---

## 💻 System & Hardware Requirements

Check your OS and processor first, then choose how to run speech recognition. Memory and disk figures are estimates based on model size and typical usage. An existing server lets you skip Python and model downloads.

### macOS

| Check | Local recognition | Existing service |
| --- | --- | --- |
| OS and architecture | macOS 14+, M1 or later | macOS 14+, M1 or later |
| CPU and GPU | Integrated Apple GPU | No additional requirements |
| Memory | 8 GB for light use, 16 GB recommended, 24 GB with local speaker identification | 8 GB or more |
| Free space | About 4 GB, preferably 10 GB for models and recordings | About 500 MB plus room for recordings |
| Service | Python 3.11+, MLX, Qwen3-ASR 1.7B 8bit | OpenAI-compatible transcription |
| Package | `.dmg` | `.dmg` |

Check your chip and memory in **About This Mac**. We recommend macOS 15 or later for frequent meeting recording.

### Windows & Linux

| Check | Local GPU | Local CPU | Existing service |
| --- | --- | --- | --- |
| OS and architecture | Windows 10 / 11, or Linux (kernel 5.15+), x64 / ARM64 | Windows 10 / 11, or Linux (kernel 5.15+), x64 / ARM64 | Windows 10 / 11, or Linux (kernel 5.15+), x64 / ARM64 |
| CPU and GPU | CUDA or ROCm GPU, 6 GB+ VRAM recommended | 4+ cores, no dedicated GPU required | No dedicated GPU required |
| Memory | 8 GB+ | 4 GB+ (8 GB recommended) | 4 GB+ |
| Free space | 15 GB+ | 4 GB+ | 500 MB+ |
| Service | Python, PyTorch, Transformers, Qwen3-ASR 1.7B | Python, sherpa-onnx, Qwen3-ASR 0.6B INT8 | OpenAI-compatible HTTPS transcription |
| Package | `.exe` / `.deb` / `.rpm` | `.exe` / `.deb` / `.rpm` | `.exe` / `.deb` / `.rpm` |

On Windows, open **Task Manager → Performance**. On Linux, use a Wayland or X11 desktop and check the architecture with `uname -m`. For local recognition, confirm [backend support](services/local-asr/README.md) for your OS, architecture and drivers, particularly on ARM64.

---

## 🤖 One-Click Deployment with Your AI Agent (Recommended)

Paste this prompt into Claude Code, Codex, Cursor or your preferred coding assistant.

```text
Install and verify Lingnan Voice Input (https://github.com/Xueheng-Li/lingnan-voice-input) on this device.

1. Start with read-only checks. Detect OS and version, CPU architecture and core count, GPU and drivers, VRAM, system memory and free disk space. On Linux also detect the distribution, package manager and current desktop session (Wayland or X11). Check package and backend availability and summarize your findings.

2. Before changing anything, ask one short round of questions. Skip details you already detected.
   - Installation: download the official prebuilt package from GitHub Releases (recommended default, no Xcode, Visual Studio or Rust toolchain needed), or build from source?
   - Recognition: use the local option you recommend or an existing service? For remote recognition, ask for the HTTPS base URL and, on Windows or Linux, model ID. On Mac check support for Qwen3-ASR-1.7B. Explain where audio and enabled hotwords will go. Let me enter credentials locally.

3. By default, download the matching package and SHA256SUMS.txt from the same release. Verify SHA-256 by exact filename and stop on mismatch. Copy the Mac app from the DMG to Applications, save the Windows EXE in a permanent folder, or install the DEB with apt on Debian/Ubuntu or the RPM with dnf on Fedora/RHEL. Only build the client if I choose to or no matching package exists.

4. For local recognition, follow services/local-asr/README.md at the same revision, use a .venv in that directory and bind to 127.0.0.1:19527. Use MLX on Apple Silicon. On Windows or Linux, use Transformers with a compatible dedicated GPU verified by PyTorch. For CPU, download and extract Qwen3-ASR 0.6B INT8 and run sherpa-onnx. For remote recognition, configure the endpoint and skip local models.

5. Check /v1/models and set the model ID on Windows or Linux, then launch the app. On Windows and Linux also run --self-check and --list-devices. Only transcribe audio I approve. Guide me through microphone access, Mac Accessibility or Linux AT-SPI and the separate shortcut and keyboard permissions on Wayland. Explain clipboard behavior, startup, first dictation and updates. Distinguish verified results from steps I still need to try.
```

---

## ✨ Key Features

### Desktop Dictation (`apps/macos`, `apps/desktop`)

- **Global hotkeys** — On macOS, hold left `Option` for 0.35 seconds to start and release to stop, or choose another gesture. On Windows and Linux, press `Ctrl+Shift+R` to start and again to stop. You can cancel recording at any time on all three platforms.
- **Local voice activity detection** — Natural pauses split speech into segments. macOS includes Silero VAD 6.2.3 for CoreML. Windows and Linux use audio levels unless you load a local Silero ONNX model. With Silero, you can adjust the silence threshold in Standard mode.
- **Three transcription modes** — Choose Standard, Realtime, or Hybrid for near-real-time dictation. In Hybrid mode, macOS can show provisional text at the cursor as you speak. Windows and Linux insert only finalized text.
- **Menu bar and system tray** — A floating capsule at the bottom of the screen shows recording and transcription status. On macOS, an additional indicator can follow the cursor using Accessibility APIs.
- **Safe insertion and review** — Password fields and app switches can block insertion. If insertion is uncertain, review and copy the text from the dictation card. All three platforms can automatically copy the full transcript when you finish. Windows and Linux also check for a locked screen and can store remote service tokens in the system credential store.
- **Local speech cleanup and hotwords** — Local rules from `DisfluencyFilter` remove fillers and repeated syllables. Add names and technical terms in the hotword editor. The client sends them via `prompt` and, when configured, `context`.
- **Dual-stream meeting recording and AI meeting minutes** — macOS, Windows and Linux can capture system audio and microphone input together. On Windows and Linux, start recording from the tray and stop to transcribe and save the original mixed WAV and Markdown notes. macOS also includes a meeting list and optional local speaker identification aligned with the transcript.
- **Optional AI text polishing** — In Standard mode, macOS, Windows and Linux can send transcribed text to the OpenAI-compatible LLM service you choose for cleanup and punctuation.

### Mobile Apps, Shared Models, and Local Services

- **iOS, Custom Keyboard & Apple Watch (`apps/ios`)**: 5-tab SwiftUI app (Dictation, Todos, Meetings, Voice Memos, Settings, plus Thought Diary), a system-wide custom voice keyboard extension backed by App Group + Darwin Notification IPC, crash-recoverable meeting recording, and an Apple Watch companion app with chunked `WatchConnectivity` transfer.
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
├── .github/workflows/                  # Desktop and ASR checks, native packages and releases
├── apps/
│   ├── desktop/                        # Windows / Linux desktop dictation client (Rust)
│   │   ├── app/                        # Dictation, windows, cards and CLI
│   │   ├── core/                       # Audio, segmentation, transcription and cleanup
│   │   ├── platform/                   # Microphone, shortcuts, tray and text insertion
│   │   ├── packaging/                  # Debian script and RPM spec
│   │   ├── lingnan-voice-input.desktop # Linux launcher
│   │   ├── Cargo.toml                  # Rust workspace and shared dependencies
│   │   ├── Cargo.lock                  # Locked dependency versions
│   │   └── README.md                   # Developer, configuration and test guide
│   ├── macos/                          # macOS menu bar app & unit tests (XcodeGen)
│   │   ├── project.yml                 # XcodeGen configuration
│   │   ├── env.example                 # LLM configuration example
│   │   ├── Voice2Text/                 # Swift app, audio and icons
│   │   └── Voice2TextTests/            # Unit tests
│   └── ios/                            # iOS app, Keyboard extension, Watch app & tests
│       ├── project.yml                 # XcodeGen targets
│       ├── env.example                 # LLM configuration example
│       ├── Shared/                     # Shared Swift code
│       ├── Voice2TextiOS/              # Main app
│       ├── Voice2TextKeyboard/         # Voice keyboard
│       ├── Voice2TextWatch/            # Watch companion
│       ├── Voice2TextiOSTests/         # Unit tests and audio fixtures
│       └── Voice2TextiOSUITests/       # UI tests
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

### Install from GitHub Releases (Recommended)

Download one matching package and `SHA256SUMS.txt` from the same [GitHub Release](https://github.com/Xueheng-Li/lingnan-voice-input/releases). Compare the SHA-256 digest with the line for that filename before installing.

| System | Package and installation |
| --- | --- |
| Apple Silicon Mac | Check `shasum -a 256 Voice2Text-macos-arm64.dmg`. Open the image and drag Voice2Text to Applications. |
| Windows | Save the x86_64 or arm64 EXE to a permanent folder, check `Get-FileHash .\Voice2Text-windows-*.exe` in PowerShell, then double-click the file. |
| Debian / Ubuntu | Download the amd64 or arm64 DEB. After verification run `sudo apt install ./voice2text_*.deb`. |
| Fedora / RHEL | Download the x86_64 or aarch64 RPM. After verification run `sudo dnf install ./voice2text-*.rpm`. |

On Linux, keep just this package and the checksum file in a new folder. Run `sha256sum --ignore-missing -c SHA256SUMS.txt` there and look for `OK` next to your package. DEBs are built on Ubuntu and RPMs on Fedora. Older distributions may lack the required system libraries.

The Mac app is ad-hoc signed and has not been notarized by Apple. If first launch is blocked, confirm the source and checksum before running the following command.

```sh
xattr -dr com.apple.quarantine /Applications/Voice2Text.app
```

### Choose a Speech Recognition Service

- **Local** — Follow the [local ASR guide](services/local-asr/README.md). Use MLX on Mac, Transformers on a compatible Windows or Linux GPU, or sherpa-onnx on a CPU. Check `http://127.0.0.1:19527/v1/models` for the model ID.
- **Existing service** — Enter the base URL in ASR settings. The Mac app requests `Qwen3-ASR-1.7B`, so check that your server accepts that name. On Windows and Linux use HTTPS and enter the model ID under **听写**. Audio and enabled hotwords go to your chosen service.

### Try Dictation

Allow microphone access and place the cursor in a text field.

- **Mac** — Enable Accessibility in System Settings → Privacy & Security. Hold left `Option` for about 0.35 seconds to speak and release to finish. Capturing system audio for meetings also requires Screen Recording.
- **Windows** — Press `Ctrl+Shift+R` to start and again to stop. Right-click the tray microphone to open settings.
- **Linux** — Open Voice2Text from the applications menu. Use `Ctrl+Shift+R` on X11 or your assigned shortcut on Wayland. Automatic insertion needs AT-SPI and, on Wayland, separate keyboard access.

Windows and Linux copy the full text by default. If a dictation card appears, check the text field before pasting.

### Optional AI Text Polishing

Dictation works without an LLM. To enable polishing, enter the API base URL, model and API key in **LLM Settings**, save, then turn on **默认使用 AI 润色**. Windows and Linux store keys entered here in the system credential store. `LLM_API_KEY` takes precedence.

On Windows and Linux, configuring an LLM automatically sends meeting transcripts to that service for minutes, even when dictation polishing is off. Without an LLM, the client exports the transcript alone. See also [ASR configuration](docs/asr-service.md) and [speaker identification](docs/diarization-service.md).

---

## 🛠️ Developer Reference

### Windows and Linux Client

Install stable Rust. Windows needs Visual Studio Build Tools with Desktop development with C++, the matching MSVC tools and Windows SDK. On Debian or Ubuntu run `sudo apt install build-essential pkg-config libasound2-dev`. On Fedora run `sudo dnf install gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel`.

```sh
cd apps/desktop
cargo build --release --locked
cargo run --release --locked -- --self-check
```

Run the commands from the repository root. The binary is in `target/release/`. See the [desktop developer guide](apps/desktop/README.md) for configuration and tests.

### macOS Client

Use Xcode 16+ and XcodeGen (`brew install xcodegen`). From the repository root, generate the project and choose one signing option.

```bash
cd apps/macos
xcodegen generate

# With an Apple Development certificate
xcodebuild -project Voice2Text.xcodeproj -scheme Voice2Text \
  -configuration Release -derivedDataPath build build

# Alternatively, use ad-hoc signing
xcodebuild -project Voice2Text.xcodeproj -scheme Voice2Text \
  -configuration Release -derivedDataPath build \
  CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_ALLOWED=YES build
```

Copy `build/Build/Products/Release/Voice2Text.app` to `/Applications`.

### iOS and watchOS (Optional)

Use Xcode 16+ with iOS 17+ and watchOS 10+ simulator runtimes. The mobile apps connect to a Mac on the same LAN or a self-hosted HTTPS service.

```bash
cd apps/ios
xcodegen generate
xcodebuild -project Voice2TextiOS.xcodeproj -scheme Voice2TextiOS \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' build
```

Before deploying to a physical iPhone or Apple Watch, replace `com.example.lingnanvoice` with your own reverse-domain prefix and configure signing in Xcode. See [docs/ios-and-watch.md](docs/ios-and-watch.md).

---

## 🧪 Tests

See the [desktop tests](apps/desktop/README.md#开发与测试) and [offline ASR tests](services/local-asr/README.md#离线测试).

---

## 📄 License

Released under the [MIT License](LICENSE) — Copyright (c) 2026 Xueheng Li.
Bundled CoreML Silero VAD model is derived from [Silero VAD](https://github.com/snakers4/silero-vad) (MIT License).
