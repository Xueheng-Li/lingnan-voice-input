# 🎙️ Lingnan Voice Input（岭南语音输入法）

[English README](README_EN.md)

支持 **Apple M 系列芯片 Mac、Windows 与 Linux** 的本地离线语音输入法。把光标放进输入框，按下快捷键就能开始听写。三端都可以在本机运行 **Qwen3-ASR**，也可以连接兼容 OpenAI `/v1/audio/transcriptions` 的语音识别服务。

三端均支持双流会议录音与 AI 会议纪要。Mac 内置 **CoreML Silero VAD**。[Windows 与 Linux 客户端](docs/windows-and-linux.md)可加载本地 Silero ONNX 模型，未加载时按音量切段。

日常使用推荐从 [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases) 直接下载官方安装包。下载后按[快速上手指南](#从-github-releases-下载安装推荐)安装客户端并配置识别服务。

> 仓库也保留了 iOS 应用、自定义语音键盘与 Apple Watch 伴侣源码。iPhone 输入法已有较长时间未更新。

---

## 💻 系统与硬件配置要求

先看系统和处理器，再按内存、显卡和剩余磁盘空间选择识别方式。下表是日常使用的配置建议，内存与空间按模型大小和运行开销估算。连接已有服务时，无需安装 Python 或下载模型。

### macOS

| 自查项 | 本机识别 | 连接已有服务 |
| --- | --- | --- |
| 系统与架构 | macOS 14.0+，Apple M1 及以上 | macOS 14.0+，Apple M1 及以上 |
| 处理器与显卡 | 使用 Apple 芯片内置 GPU | 无额外要求 |
| 内存 | 8 GB 可轻量试用，建议 16 GB，同时识别说话人建议 24 GB | 建议 8 GB 以上 |
| 可用空间 | 约 4 GB，建议留出 10 GB 存放模型与录音 | 约 500 MB，录制会议请另留空间 |
| 识别服务 | Python 3.11+、MLX、Qwen3-ASR 1.7B 8bit | 兼容 OpenAI 的转写服务 |
| 安装包 | `.dmg` | `.dmg` |

在「关于本机」查看芯片和内存。经常录制会议，建议使用 macOS 15 或更高版本。

### Windows 与 Linux

| 自查项 | 本机独显识别 | 本机 CPU 识别 | 连接已有服务 |
| --- | --- | --- | --- |
| 系统与架构 | Windows 10 / 11，或 Linux（内核 5.15+），x64 / ARM64 | Windows 10 / 11，或 Linux（内核 5.15+），x64 / ARM64 | Windows 10 / 11，或 Linux（内核 5.15+），x64 / ARM64 |
| 处理器与显卡 | 兼容 CUDA 或 ROCm 的显卡，建议 6 GB 以上显存 | 建议 4 核以上，无需独显 | 无需独显 |
| 内存 | 8 GB 以上 | 4 GB 以上（建议 8 GB） | 4 GB 以上 |
| 可用空间 | 建议 15 GB 以上 | 建议 4 GB 以上 | 建议 500 MB 以上 |
| 识别服务 | Python、PyTorch、Transformers、Qwen3-ASR 1.7B | Python、sherpa-onnx、Qwen3-ASR 0.6B INT8 | 兼容 OpenAI 的 HTTPS 转写服务 |
| 安装包 | `.exe` / `.deb` / `.rpm` | `.exe` / `.deb` / `.rpm` | `.exe` / `.deb` / `.rpm` |

Windows 在「任务管理器 → 性能」查看硬件。Linux 需图形桌面（Wayland 或 X11），用 `uname -m` 查看架构。选择本机识别前，请确认[后端依赖](services/local-asr/README.md)支持自己的系统、架构和驱动，尤其是 ARM64 设备。

---

## 🤖 用你的 AI Agent 一键自动部署（推荐）

把下面这段话发给 Claude Code、Codex、Cursor 或你常用的编程助手。它会先检查设备，再请你确认安装方式和识别服务。

```text
请在当前设备上安装并验证岭南语音输入法（https://github.com/Xueheng-Li/lingnan-voice-input）。

1. 先只读检测系统与版本、CPU 架构和核心数、显卡型号与驱动、显存、内存和可用磁盘。Linux 另查发行版、包管理器和当前桌面协议（Wayland / X11）。核对可用的发行包与识别后端，简要告诉我检测结果。

2. 在改动环境前，根据检测结果只问一轮，已检测到的信息不用再问。
   - 安装方式：直接下载官方 GitHub Releases 预编译安装包（默认推荐，无需安装 Xcode / Visual Studio / Rust 编译环境），还是从源码编译？
   - 识别方式：使用你推荐的本机方案，还是连接已有服务？如用远端，请我给出 HTTPS 基础地址，Windows 或 Linux 另需模型名，Mac 需服务支持 Qwen3-ASR-1.7B，说明录音和已启用的热词会发往哪里。令牌由我在本机填写。

3. 默认下载同一版本的匹配安装包与 SHA256SUMS.txt，按完整文件名核对 SHA-256。不一致就停止。Mac 将 .dmg 中的应用拖入「应用程序」，Windows 将 .exe 存到固定目录，Debian / Ubuntu 用 apt 安装 .deb，Fedora / RHEL 用 dnf 安装 .rpm。仅在我明确选择编译或没有匹配包时，才按开发者说明构建客户端。

4. 本机识别请按同版本 services/local-asr/README.md 在该目录的 .venv 中配置并启动服务，监听 127.0.0.1:19527。Apple Silicon 用 MLX，Windows / Linux 的兼容独显经 PyTorch 验证后用 Transformers，否则用 CPU 和 sherpa-onnx，先下载解压 Qwen3-ASR 0.6B INT8。远端模式直接配置服务，不下载本地模型。

5. 核对 /v1/models，Windows 与 Linux 按结果设置模型名，启动应用。Windows / Linux 另跑 --self-check 和 --list-devices。只用我同意发送的音频试转写。引导我授予麦克风、Mac 辅助功能或 Linux AT-SPI 权限，Wayland 分别确认快捷键与键盘授权。提醒我留意剪贴板。列出启动、试说和更新方法，区分实测结果与仍需我试用的项目。
```

---

## ✨ 核心特性

### 桌面语音输入法（`apps/macos`、`apps/desktop`）

- **全局热键即按即说**：macOS 默认长按左 `Option` 键 0.35 秒开始听写，松开结束，也可切换热键手势。Windows 与 Linux 默认按 `Ctrl+Shift+R` 开始，再按一次结束。三个平台都可随时取消录音。
- **本地 VAD 智能切段**：按自然停顿自动分段转写。macOS 内置 CoreML 版 Silero VAD 6.2.3，Windows 与 Linux 未加载本地 ONNX 版 Silero VAD 时默认按音量切段。使用 Silero 时可调节标准模式的静音时长。
- **三种转写模式**：支持标准模式（Standard）、实时模式（Realtime）与混合近实时模式（Hybrid）。在混合模式下，macOS 可在光标处边说边显示暂定文本，Windows 与 Linux 只插入定稿文本。
- **系统托盘与底部状态胶囊**：客户端常驻菜单栏或系统托盘，屏幕底部的悬浮胶囊显示录音与转写状态。macOS 还可通过无障碍接口让状态提示跟随光标。
- **落字安全保护与听写卡片**：检测到密码框或前台应用切换时暂停插入，无法确认落字时可在听写卡片中核对、复制。各平台均可在听写结束后自动复制全文。Windows 与 Linux 还会检查锁屏状态，并可将远端服务令牌存入系统凭据库。
- **本地口语清理与热词偏置**：用本地规则（`DisfluencyFilter`）过滤语气词和单字口吃。在图形界面中维护人名、术语等热词，客户端通过 `prompt` 字段发送热词，并可按服务配置同时发送 `context` 字段。
- **双流会议录音与 AI 会议纪要**　macOS、Windows 与 Linux 都支持同时录制系统声音和麦克风。Windows 与 Linux 可从托盘一键录音，停止后自动转写，保存原始混音录音和 Markdown 会议记录。macOS 还内置会议列表，支持可选的本地说话人识别与对齐。
- **AI 文字润色（可选）**　macOS、Windows 与 Linux 都可在标准模式下润色听写文字。开启后，转写文字会发往你配置的兼容 OpenAI 的大语言模型服务。

### iOS 端、自定义键盘与 Apple Watch（`apps/ios`）

- **五标签页主应用**：包含语音输入、待办、会议录音、语音备忘与设置，并附带思想日记时间线。
- **系统级语音键盘扩展**：在任意 iOS 应用中切换到自定义键盘，通过 App Group 与 Darwin Notification 联动主应用后台完成录音、转写与可选润色并回填文字。
- **会议录音与恢复**：支持后台分段录音、并行转写、崩溃恢复引擎与可选的说话人识别对齐。
- **Apple Watch 伴侣应用**：支持手表端快捷启动分频道录音、本地分块落盘并通过 `WatchConnectivity` 自动回传 iPhone 完成转写。

### 本地离线推理服务（`services/`）

- **Apple Silicon 本地 MLX ASR（`services/local-asr`）**：基于 `mlx-audio` 运行 `Qwen3-ASR-1.7B-8bit`，暴露 OpenAI 兼容 `/v1/audio/transcriptions`、`/v1/models` 与异步任务 `/v1/jobs`，内置防失控解码保护与热词注入。同一套[本地 ASR 服务](services/local-asr/README.md)也可在 Windows 与 Linux 上使用 CPU 或兼容的独立显卡运行。
- **可选本地说话人识别（`services/diarization`）**：基于 FastAPI 队列提供「先转写、后对齐」的说话人标签识别服务，不改写原始转写文本。

---

## 🏗️ 系统架构

下图以 macOS 和 iOS 为例。

```text
+----------------------------------+    +------------------------------------+
| macOS App (apps/macos)           |    | iOS / Keyboard / Watch (apps/ios)  |
| - CGEventTap 全局听写热键        |    | - SwiftUI 5-Tab + 键盘扩展 IPC     |
| - AVAudioEngine + ScreenCapture  |    | - WatchConnectivity 音频回传       |
| - CaretLocator + 底部状态胶囊    |    | - 会议录音 / 语音备忘 / 待办       |
+-----------------+----------------+    +------------------+-----------------+
                  |                                        |
                  +-------------------+--------------------+
                                      | 共用 CoreML Silero VAD (shared/vad)
                                      v
                 WAV 16kHz Mono + 可选热词 context (HTTP / HTTPS)
                                      |
          +---------------------------+---------------------------+
          v                                                       v
+----------------------------------+            +----------------------------------+
| Local MLX ASR (127.0.0.1:19527)  |            | Optional Services                |
| 或任意 OpenAI 兼容 ASR 服务      |            | - OpenAI 兼容 LLM (润色/纪要)    |
| - /v1/audio/transcriptions       |            | - Diarization (:19528, 说话人)   |
| - /v1/models / /v1/jobs          |            +----------------------------------+
+----------------------------------+
```

Windows 与 Linux 客户端使用能量法或可选的 Silero ONNX 模型切段，通过同一 HTTP 接口发送 16 kHz 单声道 WAV。

更详细的设计与音频可靠性说明请参阅 [系统架构文档](docs/architecture.md)。

---

## 📂 项目目录结构

```text
lingnan-voice-input/
├── README.md                           # 中文主说明文档（含 AI Agent 自动部署指南）
├── README_EN.md                        # English README
├── LICENSE                             # MIT 许可证
├── .gitignore                          # Xcode / Swift / Python / 密钥 / 大权重忽略规则
├── .env.example                        # Apple 端环境变量与 LLM 配置示例
├── .github/workflows/                  # 桌面客户端与 ASR 测试、各平台打包与发布
├── apps/
│   ├── desktop/                        # Windows / Linux 桌面听写客户端（Rust）
│   │   ├── app/                        # 听写流程、窗口、卡片与命令行
│   │   ├── core/                       # 音频、切段、转写与口语清理
│   │   ├── platform/                   # 麦克风、热键、托盘与文本输入
│   │   ├── packaging/                  # Debian 打包脚本与 RPM 规格文件
│   │   ├── lingnan-voice-input.desktop # Linux 桌面入口
│   │   ├── Cargo.toml                  # Rust 工作区与共享依赖
│   │   ├── Cargo.lock                  # 锁定的依赖版本
│   │   └── README.md                   # 开发、配置与测试说明
│   ├── macos/                          # macOS 菜单栏语音输入与会议记录应用
│   │   ├── project.yml                 # XcodeGen 工程描述（引用 ../../shared/vad）
│   │   ├── env.example                 # macOS 端 LLM 配置示例
│   │   ├── Voice2Text/                 # Swift 源码与音频/图标资源
│   │   └── Voice2TextTests/            # 单元测试套件
│   └── ios/                            # iOS 主应用 + 键盘扩展 + watchOS 伴侣应用
│       ├── project.yml                 # XcodeGen 多 Target 工程描述
│       ├── env.example                 # iOS 端 LLM 配置示例
│       ├── Shared/                     # 主应用、键盘扩展与 Watch 共享代码
│       ├── Voice2TextiOS/              # iOS 主应用源码
│       ├── Voice2TextKeyboard/         # 自定义语音键盘扩展
│       ├── Voice2TextWatch/            # watchOS 伴侣录音应用
│       ├── Voice2TextiOSTests/         # 单元测试与合成语音 VAD 夹具
│       └── Voice2TextiOSUITests/       # UI 测试
├── shared/
│   └── vad/                            # macOS 与 iOS 共用的 Silero VAD CoreML 引擎
│       ├── LICENSE-silero-vad.txt      # Silero VAD MIT 许可
│       ├── Sources/                    # CoreML 推理封装与流式切段器
│       ├── Resources/
│       │   └── SileroVAD16k.mlmodelc/  # 预编译 FLOAT32 CoreML 模型（开箱即用）
│       └── Tools/
│           └── convert_silero_coreml.py # CoreML 模型复现转换脚本
├── services/
│   ├── local-asr/                      # 本地 ASR 服务（:19527）
│   │   ├── README.md
│   │   ├── backends/
│   │   ├── requirements.txt
│   │   ├── requirements-base.txt / requirements-test.txt
│   │   ├── server.py
│   │   ├── start.sh / stop.sh
│   │   └── tests/
│   └── diarization/                    # 可选：本地会议说话人识别服务（:19528）
│       ├── README.md
│       ├── requirements.txt
│       ├── server.py / worker.py / diarize_engine.py / align.py / merge.py / db.py
│       ├── start.sh / stop.sh
│       └── tests/
└── docs/                               # 开源技术与部署文档
    ├── architecture.md                 # 系统架构、VAD、混合转写与可靠性设计
    ├── asr-service.md                  # 本地 MLX 与远端 vLLM ASR 部署指南
    ├── diarization-service.md          # 可选说话人识别服务与模型准备
    ├── windows-and-linux.md            # Windows 与 Linux 桌面听写配置指南
    └── ios-and-watch.md                # iOS、键盘扩展与 Apple Watch 签名编译说明
```

---

## 🚀 手动快速上手

### 从 GitHub Releases 下载安装（推荐）

从 [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases) 下载一个与设备匹配的安装包和同版本的 `SHA256SUMS.txt`，把这两个文件放入空文件夹。核对文件名与 SHA-256 后再安装。[Windows 与 Linux 指南](docs/windows-and-linux.md)列出了各架构的文件名和校验命令。

| 系统 | 安装方法 |
| --- | --- |
| Apple M 系列芯片 Mac | 用 `shasum -a 256 Voice2Text-macos-arm64.dmg` 核对摘要。打开磁盘镜像，把 Voice2Text 拖入「应用程序」 |
| Windows | 选择 x64 或 ARM64 的 `.exe`，保存到固定目录，双击运行 |
| Debian / Ubuntu | 在该文件夹中运行 `sudo apt install ./voice2text_*.deb` |
| Fedora / RHEL | 在该文件夹中运行 `sudo dnf install ./voice2text-*.rpm` |

Linux 的 DEB 在 Ubuntu 构建，RPM 在 Fedora 构建。较旧的发行版可能缺少所需版本的系统库，请留意安装时的依赖提示。

Mac 版采用 ad-hoc 临时签名，未经 Apple 公证。若首次打开受阻，请先确认下载来源和校验结果，再在终端执行：

```sh
xattr -dr com.apple.quarantine /Applications/Voice2Text.app
```

### 选择识别服务

- **在本机识别**　按[本地 ASR 服务说明](services/local-asr/README.md)启动服务。Mac 选 MLX，Windows 和 Linux 有兼容独显时选 Transformers，使用 CPU 时选 sherpa-onnx。打开 `http://127.0.0.1:19527/v1/models` 查看模型名。
- **使用已有服务**　在菜单栏或托盘中填写服务基础地址。Mac 固定请求 `Qwen3-ASR-1.7B`，请确认服务支持该名称。Windows 与 Linux 需使用 HTTPS，并在「听写」中填写模型名。录音和启用的热词会发给所选服务。

### 第一次听写

允许应用使用麦克风，把光标放在普通文本框里，试说一句「今天下午三点开会」。

- **Mac**　在「系统设置 → 隐私与安全」中允许「辅助功能」。长按左 `Option` 约 0.35 秒开始说话，松开结束。会议录制系统声音还需屏幕录制权限。
- **Windows**　按 `Ctrl+Shift+R` 开始，再按一次结束。右键单击通知区域的麦克风可打开设置。
- **Linux**　从应用菜单启动 Voice2Text。X11 使用 `Ctrl+Shift+R`，Wayland 使用系统授权的快捷键。自动上屏需要辅助功能（AT-SPI），Wayland 还需单独授权键盘操作。

Windows 与 Linux 默认在听写结束后复制全文。若出现听写卡片，请先核对输入框中已有的文字，再补齐缺少的部分。

### AI 文字润色（可选）

听写无需大语言模型。如需润色，打开「LLM 设置…」，填写 API 地址、模型和密钥，保存后勾选「默认使用 AI 润色」。Windows 与 Linux 优先读取 `LLM_API_KEY`，在窗口中填写的密钥保存在系统凭据库。

在 Windows 与 Linux 上，配置好大语言模型后，会议转写文字会自动发给该服务生成纪要，与听写润色开关无关。未配置时只导出逐字稿。另见 [ASR 服务配置](docs/asr-service.md)与[说话人识别](docs/diarization-service.md)。

---

## 🛠️ 开发者参考

### Windows 与 Linux 客户端

安装 Rust stable。Windows 需 Visual Studio Build Tools 中的「使用 C++ 的桌面开发」、对应架构的 MSVC 与 Windows SDK。Debian / Ubuntu 执行 `sudo apt install build-essential pkg-config libasound2-dev`，Fedora 执行 `sudo dnf install gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel`。

```sh
cd apps/desktop
cargo build --release --locked
cargo run --release --locked -- --self-check
```

从仓库根目录开始执行。程序生成在 `target/release/`，配置与测试见[桌面客户端说明](apps/desktop/README.md)。

### macOS 客户端

安装 Xcode 16+ 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`），建议额外预留 15 至 30 GB。从仓库根目录进入工程，生成项目后选择一种签名方式。

```bash
cd apps/macos
xcodegen generate

# 方式 A：使用 Apple Development 证书签名
xcodebuild -project Voice2Text.xcodeproj -scheme Voice2Text \
  -configuration Release -derivedDataPath build build

# 方式 B：没有证书时使用 ad-hoc 签名
xcodebuild -project Voice2Text.xcodeproj -scheme Voice2Text \
  -configuration Release -derivedDataPath build \
  CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_ALLOWED=YES build
```

将 `build/Build/Products/Release/Voice2Text.app` 复制到 `/Applications`。

### iOS 与 watchOS 客户端（可选）

需要 Xcode 16+、iOS 17.0+ 和 watchOS 10.0+，模拟器构建需安装对应的运行时。移动端可连接同一局域网下的 Mac 识别服务或自建 HTTPS 服务。

```bash
cd apps/ios
xcodegen generate

# 在 iOS 模拟器中构建验证（不要附加 -sdk iphonesimulator，以便同步构建内嵌的 watchOS 目标）
xcodebuild -project Voice2TextiOS.xcodeproj \
  -scheme Voice2TextiOS \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  build
```

真机部署前，请将工程中的 `com.example.lingnanvoice` 占位符替换为你自己的 Bundle Identifier 前缀并在 Xcode 中绑定你的开发团队。完整步骤见 [iOS 与 Apple Watch 编译指南](docs/ios-and-watch.md)。

---

## 🧪 运行测试

```bash
# 本地 ASR 服务离线测试（无需 GPU 或模型权重）
(
  cd services/local-asr
  python -m pip install -r requirements-test.txt
  python -m pytest tests/ -v -m "not slow"
)

# 说话人识别服务单元测试
cd services/diarization && pytest tests/ -v
```

macOS 与 iOS 端均包含完整的 Swift Testing / XCTest 单元测试套件，生成 `.xcodeproj` 后可在 Xcode 中按 `Cmd + U` 或通过 `xcodebuild test` 执行。Windows 与 Linux 客户端的测试见[开发与测试](apps/desktop/README.md#开发与测试)。

---

## 📄 开源许可与致谢

- 本项目基于 [MIT License](LICENSE) 开源（Copyright (c) 2026 Xueheng Li）。
- Apple 客户端内置的语音活动检测模型源自 [Silero VAD](https://github.com/snakers4/silero-vad)（MIT License，许可声明见 `shared/vad/LICENSE-silero-vad.txt`）。
- 语音识别推理基于 [Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) 与 [mlx-audio](https://github.com/Blaizzy/mlx-audio)。
