# 🎙️ Lingnan Voice Input

[中文文档](README.md)

A voice dictation and meeting transcription app primarily built for Apple Silicon (M-series) Macs, powered by **Qwen3-ASR** and on-device **CoreML Silero VAD**, featuring macOS menu bar dictation, meeting recording, and a local offline MLX inference server (the repository also includes source code for an iOS app, custom voice keyboard extension, and Apple Watch companion).

By default, transcription runs locally on Apple Silicon via MLX, while remaining compatible with any OpenAI-compatible `/v1/audio/transcriptions` endpoint and any OpenAI-compatible LLM for optional text polishing and meeting summarization.

> **Note**: The iPhone input app has not been updated in a long time; we recommend using the Mac version first.

---

## 💻 System & Hardware Requirements

First decide which mode fits your Mac: use **Local Offline MLX ASR** if you have an Apple Silicon Mac; use **Remote ASR Endpoint** if you are on an Intel Mac, have limited memory, or already run a remote OpenAI-compatible transcription server.

> Note: Memory and disk figures marked as *estimated* or *recommended* below are based on model size and typical workload headroom rather than benchmarked hard minimums on low-spec hardware.

| Dimension | Local Offline MLX ASR (Recommended) | Remote ASR Endpoint |
| --- | --- | --- |
| **Chip** | **Minimum / Recommended**: Apple Silicon (M1 or later, since MLX does not support Intel Macs) | **Minimum**: Apple Silicon (verified primary target); Intel Macs can theoretically run as a thin client, though untested<br>**Recommended**: Apple Silicon (M1 or later) |
| **OS Version** | **Minimum**: macOS 14.0 (Sonoma)<br>**Recommended**: macOS 15.0+ (single-API system + microphone meeting capture) | **Minimum**: macOS 14.0 (Sonoma)<br>**Recommended**: macOS 15.0+ |
| **Memory** | **Minimum**: 8 GB unified memory (*estimated*, for light trial only; multitasking may be tight)<br>**Recommended**: 16 GB+ unified memory (*estimated* 24 GB+ if also running optional local speaker diarization) | **Minimum**: 8 GB (*estimated*, client app + bundled CoreML Silero VAD only)<br>**Recommended**: 16 GB (comfortable headroom alongside daily apps) |
| **Free Disk Space (Runtime)** | **Minimum**: ~4 GB+ (*estimated*, including ~2.3 GB model weights and Python packages)<br>**Recommended**: 10 GB+ (*estimated*, leaving headroom for caches and meeting recordings) | **Minimum**: ~500 MB+ (*estimated*; client app + ~1.2 MB bundled Silero VAD)<br>**Recommended**: 2 GB+ (*estimated*, for local meeting recordings and transcripts) |
| **Runtime Software** | Python 3.11+ and `mlx-audio[stt]` (~2.3 GB model downloaded on first run) | No Python required; only a reachable OpenAI-compatible ASR endpoint |

- **Running vs. Building from Source**: This repository does not currently ship prebuilt binaries, so first-time setup requires building from source once on your Mac; Xcode is not needed during daily use afterward. **Building from source** additionally requires Xcode 16+, XcodeGen (`brew install xcodegen`), and ~15–30 GB of extra free disk space (*estimated*, for Xcode and build caches).
- **Mobile Note (Optional)**: The iOS app requires **iOS 17.0+** and the Apple Watch companion requires **watchOS 10.0+**. Because mobile devices do not run local LLM/ASR inference on device, they connect to a LAN Mac running the MLX service or a self-hosted HTTPS ASR server. Deploying to a physical device requires Xcode signing on a Mac (simulator builds also require the matching iOS / watchOS Simulator Runtimes in Xcode).

**Windows 11 and Linux (Debian / Ubuntu, Fedora)** both target AMD64 and ARM64 for the [desktop dictation client](#windows--linux-desktop-dictation), available as a portable download or a local source build. Memory figures are estimates. Check native inference package availability on ARM64 first.

| Deployment | Suggested hardware | ASR model |
| --- | --- | --- |
| Local GPU | 16 GB RAM, 8 GB or more VRAM, CUDA or ROCm PyTorch | Transformers · Qwen3-ASR-1.7B (FP16) |
| Local CPU | Multicore CPU, 8 GB RAM | Qwen3-ASR 0.6B INT8 (recommended), faster-whisper (compatible) |
| Existing remote ASR | No discrete GPU or local Python required | Provided by an OpenAI-compatible HTTPS endpoint |

> CPU benchmark (Debian 13, i5-13500H, four threads). Across nine synthetic clips plus silence and noise, Qwen3 averaged 1.31 s with 3.41% CER and 1,703 MiB peak RSS. An earlier faster-whisper-small run on the same 11 samples averaged 1.90 s with 17.06% CER and 837 MiB peak RSS. Both recognized 5 of 6 hotwords.

---

## 🤖 One-Click Deployment with Your AI Agent (Recommended)

If you prefer not to configure Xcode, Python, and local inference services manually, paste the prompt below directly into your coding agent (**Claude Code**, **Codex**, **Cursor**, **Hermes**, etc.). The agent will ask only a few minimal questions, then clone, configure, build, and verify the installation end to end.

```text
Please configure, build, and verify the open-source project Lingnan Voice Input (https://github.com/Xueheng-Li/lingnan-voice-input.git).

Before installing dependencies or changing my system, ask me one concise set of questions to confirm these 3 minimal parameters:
1. Deployment target: Windows 11, Linux (Debian / Ubuntu, Fedora) or macOS? Confirm OS and architecture. On Mac, build the macOS dictation app only (recommended, with local Apple Silicon MLX ASR), or also build the iOS / watchOS apps (simulator or physical device)?
2. ASR backend:
   - Option A (default for Apple Silicon Mac): deploy the local offline MLX server (Qwen3-ASR-1.7B-8bit on http://127.0.0.1:19527; first run downloads ~2.3 GB);
   - Option B: connect to my existing OpenAI-compatible ASR endpoint (ask me for the Base URL and optional Bearer Token / API Key).
   - Option C (Windows / Linux): local Qwen3-ASR-1.7B on a CUDA / ROCm GPU or Qwen3-ASR 0.6B INT8 on CPU.
3. Optional Mac add-ons: do I want to configure an OpenAI-compatible LLM for polishing and meeting summaries (if yes, ask for base_url, model, api_key), and do I need the optional local speaker diarization service (services/diarization)?

Once I reply, follow only the steps for my platform. On Windows / Linux, first download the client for my OS and architecture from this project’s GitHub Releases. Verify its SHA-256 against SHA256SUMS.txt from the same release before extracting it. If no matching package is available or glibc is incompatible, automatically build apps/desktop from source. If you need the source, reuse the current checkout if it contains apps/desktop. Otherwise, clone the repository. Follow “Windows / Linux Desktop Dictation” in README_EN.md. Check dependencies and drivers, then set up local ASR or configure remote HTTPS ASR (token via ASR_API_KEY only). Verify the model, --self-check, --list-devices and an approved WAV. Report results, required permissions and how to start and update the app.
On Linux, detect the distribution (apt on Debian/Ubuntu, dnf on Fedora) and desktop protocol (XDG_SESSION_TYPE / WAYLAND_DISPLAY), then during final verification list only the system portal permissions I need to grant manually on Wayland (GlobalShortcuts and RemoteDesktop) or use native X11 auto-paste on X11.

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
   - In services/local-asr, install the test dependencies from requirements-test.txt, then run python -m pytest tests/ -v;
   - Confirm macOS (and selected iOS) builds exit with code 0;
   - Launch the macOS app if installed and list the exact macOS permissions I need to toggle manually (Privacy & Security > Accessibility and Microphone).
```

---

## ✨ Key Features

- **macOS Menu Bar Dictation (`apps/macos`)**: Hold Left `Option` (0.35s) to speak and release to insert text at the cursor, or cancel anytime with `Esc`. Includes Standard, Realtime, and Hybrid near-realtime provisional typing modes, caret-tracking indicator, floating level capsule, Secure Input / target-switch protection, rule-based local disfluency removal, custom hotword biasing, and dual-stream meeting recording via `ScreenCaptureKit`.
- **iOS, Custom Keyboard & Apple Watch (`apps/ios`)**: 5-tab SwiftUI app (Dictation, Todos, Meetings, Voice Memos, Settings, plus Thought Diary), a system-wide custom voice keyboard extension backed by App Group + Darwin Notification IPC, crash-recoverable meeting recording, and an Apple Watch companion app with chunked `WatchConnectivity` transfer.
- **Shared CoreML Silero VAD (`shared/vad`)**: Precompiled FLOAT32 CoreML Silero VAD 6.2.3 model and streaming Swift segmentation pipeline shared between macOS and iOS with zero runtime downloads.
- **Local MLX ASR & Optional Diarization (`services/`)**: FastAPI + `mlx-audio` Qwen3-ASR server (`:19527`) with runaway-decode protection and hotword context injection, plus an optional transcribe-then-align speaker diarization service (`:19528`).

---

## 🏗️ Architecture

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

---

## 📂 Repository Layout

```text
lingnan-voice-input/
├── README.md                           # Chinese README (with AI Agent deployment prompt)
├── README_EN.md                        # English README
├── LICENSE                             # MIT License
├── .gitignore
├── .env.example                        # Unified configuration template
├── apps/
│   ├── desktop/                        # Windows / Linux desktop dictation client (Rust)
│   ├── macos/                          # macOS menu bar app & unit tests (XcodeGen)
│   └── ios/                            # iOS app, Keyboard extension, Watch app & tests
├── shared/
│   └── vad/                            # Shared CoreML Silero VAD sources, model & converter
├── services/
│   ├── local-asr/                      # Local ASR (Apple Silicon MLX / Transformers / CPU, :19527)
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

Download the Windows `.zip` or Linux `.tar.gz` for your architecture (`x86_64` for x64, `arm64` for ARM64) from [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases). Verify it against `SHA256SUMS.txt` before extracting it. No Rust or MSVC installation is needed. Linux builds use glibc 2.35 on x64 and 2.39 on ARM64. They require ALSA at runtime. The GUI also needs X11 or Wayland client libraries, libxkbcommon, fontconfig and Chinese fonts.

If no matching package is available, glibc is incompatible or you prefer to build locally, install stable Rust. On Windows, use Visual Studio Build Tools with Desktop development with C++, MSVC for your architecture and the Windows SDK. On Debian / Ubuntu run `sudo apt install build-essential pkg-config libasound2-dev libsndfile1`. On Fedora run `sudo dnf install gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel libsndfile`.

Start at the repository root. For local ASR, install uv and set `ASR_JOBS_DIR` outside the repository as described in the [service guide](services/local-asr/README.md). For this CPU example, extract the [model archive](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2) under `.cache/lingnan/` in your home directory, keeping its top-level folder.

```sh
cd services/local-asr
uv venv --python 3.13
uv pip install -r requirements-base.txt
uv pip install "sherpa-onnx>=2.0.4"
uv run --no-project python server.py --backend sherpa
```

For a discrete GPU, skip the last two lines and install a CUDA / ROCm build of PyTorch matching your driver in the same environment. Check that `torch.cuda.is_available()` returns true, then run `uv pip install "transformers>=5.27.1,<6"` and `uv run --no-project python server.py --backend transformers`. Once `http://127.0.0.1:19527/v1/models` returns a model ID, run the extracted `Voice2Text.exe` or `./lingnan-voice-desktop`. To build from source, open a second terminal at the repository root and run the following commands.

```sh
cd apps/desktop
cargo build --workspace --locked
cargo run --locked -- --self-check
cargo run --locked -- --list-devices
cargo run --locked
```

For remote ASR, skip the local service and start the client with `--config client.json` (from source, use `cargo run --locked -- --config client.json`). Set the HTTPS base URL and model ID per the [client guide](apps/desktop/README.md) and save the token in the system credential store through the service settings. `ASR_API_KEY` takes precedence. Audio and any enabled hotword prompts go to that service.

Set `SHERPA_ASR_MODEL` for a different model directory. For faster-whisper, install `faster-whisper>=1.2.1` and use `--backend cpu` with `CPU_ASR_MODEL` (default `tiny`). Check `/v1/models` for the loaded model ID.

For local ASR unit tests, run `uv pip install -r requirements-test.txt` followed by `uv run --no-project python -m pytest tests/ -v` in `services/local-asr`.

Toggle dictation with Ctrl+Shift+R or the terminal space bar. For permissions and troubleshooting, see [docs/windows-and-linux.md](docs/windows-and-linux.md). Windows uses WASAPI for audio and attempts Unicode input in classic Edit controls and modern text fields verified through UI Automation, even with a Chinese IME enabled. If the target has a higher integrity level than the app, the field is a password box or verification fails, check for any text already inserted before pressing `c` in the terminal to copy manually. On Wayland, grant GlobalShortcuts for hotkeys and RemoteDesktop for auto-paste. Request auto-paste from the tray or settings. X11 uses native shortcuts and XTest. X11 requires an editable AT-SPI target and a matching insertion event. Wayland checks the foreground process and clipboard reader. If insertion remains unconfirmed, review the recovery card before pasting. Withdrawing the temporary selection can leave the clipboard empty. Locked sessions, unknown lock state and known password fields block auto-paste. Some apps omit focus or password information. Check the cursor and avoid dictating sensitive content.

---

## 📄 License

Released under the [MIT License](LICENSE) — Copyright (c) 2026 Xueheng Li.
Bundled CoreML Silero VAD model is derived from [Silero VAD](https://github.com/snakers4/silero-vad) (MIT License).
