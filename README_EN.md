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

Copy and paste the prompt below directly into **WorkBuddy, Codex, Claude Code, Cursor**, or your preferred AI assistant. It will detect your operating system and hardware, download and install the desktop app, set up and verify the local speech recognition service end to end without pausing for confirmation at every step, and walk you through a first-use guide once everything is ready.

```text
Fully install, configure, and verify Lingnan Voice Input (https://github.com/Xueheng-Li/lingnan-voice-input) on this device.

[Execution Rules]
Run end to end autonomously without stopping after each step to ask whether to continue or asking me to choose between routine options. Handle OS and hardware detection, package download and verification, Python environment setup, local ASR service deployment, client configuration, launch, and health checks on your own, and automatically resolve routine missing dependencies or configuration issues.
Pause and give concise instructions only when you hit an objective blocker that cannot be automated:
- System permissions that I must grant manually (microphone access, macOS Accessibility, Linux AT-SPI, or Wayland GlobalShortcuts and RemoteDesktop keyboard access);
- Administrator password prompts (for example, sudo when installing .deb or .rpm packages on Linux);
- External URLs or API keys (only if I explicitly ask to connect to a remote ASR endpoint or enable optional AI text polishing).

[1. Detect OS and Hardware Automatically]
Silently detect the operating system and version, CPU architecture and core count, GPU model and driver, VRAM, system memory, and free disk space. On Linux, also detect the distribution, package manager, and desktop session type (Wayland or X11). Pick the optimal installation and recognition setup directly from the detected hardware without stopping to ask.

[2. Download, Verify, and Install the Desktop Client]
1. By default, download the latest matching prebuilt package and SHA256SUMS.txt from the same GitHub Release, and verify the SHA-256 digest by exact filename. Stop and re-download if the checksum does not match.
2. Install according to the platform:
   - macOS (Apple Silicon, macOS 14.0+): download Voice2Text-macos-arm64.dmg, mount it, and copy Voice2Text.app to /Applications/Voice2Text.app. Because the app is ad-hoc signed, after verifying the checksum assist with `xattr -dr com.apple.quarantine /Applications/Voice2Text.app` if first launch is blocked.
   - Windows (Windows 10 / 11, x64 or ARM64): download Voice2Text-windows-x86_64.exe or Voice2Text-windows-arm64.exe and save it to a permanent folder (such as %LOCALAPPDATA%\Voice2Text\).
   - Linux (Debian / Ubuntu): download voice2text_*_amd64.deb or voice2text_*_arm64.deb and run `sudo apt install ./voice2text_*.deb` in a folder containing only that package and the checksum file.
   - Linux (Fedora / RHEL): download voice2text-*.x86_64.rpm or voice2text-*.aarch64.rpm and run `sudo dnf install ./voice2text-*.rpm` in that folder.
3. Fall back to building from source (following README_EN.md and docs/windows-and-linux.md) only when no matching prebuilt package exists or system libraries are incompatible.

[3. Set Up and Start the Local Speech Recognition Service]
Unless I explicitly specify a remote OpenAI-compatible HTTPS transcription endpoint, deploy the local offline ASR service from services/local-asr/README.md at the matching revision and bind it to http://127.0.0.1:19527 (clone the matching revision to a permanent folder if needed, and point ASR_JOBS_DIR to a private folder outside the repository):
- Apple Silicon Mac: install services/local-asr/requirements.txt and "mlx-audio[stt]" in a Python 3.11+ environment and start the MLX backend via ./start.sh or uvicorn (loads Qwen3-ASR-1.7B-8bit, reported model ID: Qwen3-ASR-1.7B; set HF_ENDPOINT=https://hf-mirror.com if Hugging Face downloads are slow).
- Windows or Linux with a compatible CUDA or ROCm GPU (6 GB+ VRAM recommended, verified with `torch.cuda.is_available()` returning True): create a `.venv` in services/local-asr (recommended `uv venv --python 3.13`), install requirements-base.txt, the matching PyTorch build, and `"transformers>=5.27.1,<6"`, then start via `uv run --no-project python server.py --backend transformers` (default model ID: Qwen3-ASR-1.7B).
- Windows or Linux without a compatible dedicated GPU (CPU mode): create a `.venv` in services/local-asr, install requirements-base.txt and `"sherpa-onnx>=2.0.4"`, download and extract sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2 into `~/.cache/lingnan/` (keeping its top-level folder, or set SHERPA_ASR_MODEL), and start via `uv run --no-project python server.py --backend sherpa` (default model ID: Qwen3-ASR-0.6B-int8). If sherpa-onnx is unavailable for this architecture, fall back automatically to `--backend cpu` (faster-whisper, default model ID: faster-whisper-tiny).
- If I explicitly provide a remote HTTPS ASR base URL, skip local model downloads and configure the remote endpoint directly (let me enter any access token locally in Settings or via environment variables; never write plaintext secrets into repository files).

[4. Configure, Launch, and Verify]
1. Query http://127.0.0.1:19527/health and http://127.0.0.1:19527/v1/models (or the remote `/v1/models`) to confirm the service is healthy and read the reported model ID.
2. On Windows and Linux: write the ASR base URL and verified model ID into the default config file (`%APPDATA%\Voice2Text\config.json` on Windows, or `~/.config/Voice2Text/config.json` / `$XDG_CONFIG_HOME/Voice2Text/config.json` on Linux), run `--self-check` and `--list-devices` to verify audio processing and microphones, install missing Linux runtime packages such as libsndfile or CJK fonts (`fonts-noto-cjk`) if needed, and launch the desktop app.
   For local recognition, also set `localAsrDir` in `config.json` to the absolute path of `services/local-asr` so that on subsequent launches the client silently starts the local service in the background if needed, without requiring a separate terminal.
3. On macOS: launch `/Applications/Voice2Text.app`, confirm connectivity to http://127.0.0.1:19527 (macOS always requests model ID `Qwen3-ASR-1.7B`), and note the ready `LINGNAN_ASR_DIR` and `LINGNAN_ASR_PYTHON` paths if menu-bar start/stop is desired.
4. Only if required permissions are not yet granted, present one consolidated permission checklist for this OS and guide me through granting them (Microphone; macOS Accessibility, plus Screen Recording if capturing system audio in meetings; Linux AT-SPI, plus Wayland GlobalShortcuts and keyboard access via "授权自动上屏"). Never send live microphone audio without my approval.

[5. First-Use Onboarding After Setup Completes]
Once the desktop client and ASR service are installed and verified, briefly summarize what was installed, how to start/stop it, and what passed verification. Then deliver one clear, friendly onboarding guide covering all three items below:

1. Default hotkey and offer to customize it:
   State the default dictation shortcut for this OS, proactively ask whether I want to switch to another shortcut, and explain how to change it:
   - macOS default: hold left Option (⌥) for about 0.35 seconds to speak and release to finish (press Esc to cancel). To switch, click the menu bar icon -> "听写热键" (Dictation Hotkey) and choose left/any Option long-press, right Option hold-to-talk (short press toggles), Option double-tap, Command double-tap, Control double-tap, Shift double-tap, or Option+Command.
   - Windows and Linux (X11) default: press Ctrl+Shift+R once to start and again to stop (press Esc to cancel while recording). To change the trailing letter, open the tray menu -> "听写热键" -> "更改听写热键…" (save and restart), or pass `--key <LETTER>` at launch.
   - Linux (Wayland): uses the shortcut assigned in the system GlobalShortcuts prompt, which can be changed in system settings.

2. Explain all three input (transcription) modes (all triggered with the same hotkey above, switchable from the menu bar or tray under "转写模式" before a session starts and locked while recording):
   - Standard mode (标准模式 / Standard, default): transcribes and inserts each full segment after a pause (Silero VAD defaults to 0.8 s, selectable among 0.6 / 0.8 / 1.2 s; energy fallback uses 1.8 s). Highest accuracy and stability, and the only mode that supports optional AI text polishing. Best for everyday complete sentences.
   - Realtime mode (实时模式 / Realtime): inserts short finalized chunks after a 0.6 s pause or ~3 s of continuous speech without revising earlier text and without AI polishing. Fastest response, though segments are shorter; best for ultra-low-latency note-taking.
   - Hybrid near-realtime mode (混合近实时模式 / Hybrid): balances speed and context accuracy without AI polishing. On macOS (labeled "混合近实时（推荐）" in the menu), it displays provisional text at the cursor as you speak and revises it every 1 to 2 seconds with wider context before locking finalized text (editors that do not support in-place revision, such as VS Code or Slack, fall back to full-segment insertion). On Windows and Linux, it commits finalized segments after a 1.5 s pause or ~9 s of speech without provisional edits.

3. Highlight automatic clipboard backup:
   Explicitly tell me that "结束后复制全文到剪贴板" (Copy Full Text to Clipboard on Stop) is enabled by default on all three platforms. After every dictation session finishes, the complete transcript is automatically saved to the system clipboard, so even if focus is lost, the cursor moves to another window, or I want to reuse the paragraph elsewhere, I can press Command+V (macOS) or Ctrl+V (Windows / Linux) at any time to paste and recover the full text. If automatic insertion is blocked (for example, in a password field or after switching windows), I can also copy from the dictation card or the tray menu's recent uninserted text list.

On Windows and Linux, also mention that I can optionally create a desktop shortcut for the client or set it to start automatically when I sign in.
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
