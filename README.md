# 🎙️ Lingnan Voice Input（岭南语音输入法）

[English README](README_EN.md)

主要面向搭载 Apple M 系列芯片的 Mac 的语音输入法与会议记录应用，基于 **Qwen3-ASR** 与本地 **CoreML Silero VAD** 构建，提供 macOS 菜单栏听写、会议录音以及 Apple Silicon 本地离线 MLX 识别服务（仓库内也保留了 iOS 端、自定义语音键盘与 Apple Watch 伴侣源码）。

默认以本机 Apple Silicon 离线推理为主，同时兼容任意 OpenAI `/v1/audio/transcriptions` 语音识别接口和 OpenAI 兼容大语言模型（用于可选的文字润色与会议纪要生成）。

> **提示**：iPhone 端的输入法 App 已经很久没有更新，建议优先使用 Mac 版。

---

## 💻 系统与硬件配置要求

先确认你的 Mac 适合哪种运行方式：如果使用 Apple Silicon Mac，推荐走 **本机 MLX 离线识别**；如果使用老款 Intel Mac、内存较小，或者已经有现成的远端转写服务，可以选择 **连接已有远端 ASR 服务**。

> 说明：下表中标明「估算」或「建议」的内存与磁盘数值基于模型体量与常规开发经验推断，并非在低配机型上测出的硬性下限。

| 维度 | 本机 MLX 离线识别（推荐） | 连接已有远端 ASR 服务 |
| --- | --- | --- |
| **芯片** | **最低 / 推荐**：Apple Silicon（M1 及以上，因为 MLX 不支持 Intel Mac） | **最低**：Apple Silicon（已验证主力环境）；Intel Mac 理论上可作纯客户端，但未经实测<br>**推荐**：Apple Silicon（M1 及以上） |
| **系统版本** | **最低**：macOS 14.0（Sonoma）<br>**推荐**：macOS 15.0 及以上（会议录音支持系统声音与麦克风单接口采集） | **最低**：macOS 14.0（Sonoma）<br>**推荐**：macOS 15.0 及以上 |
| **内存** | **最低**：8 GB 统一内存（估算，仅作轻量尝试，多应用并行时可能吃紧）<br>**推荐**：16 GB 及以上统一内存（若同时启用可选的本地说话人识别，建议 24 GB 及以上，估算） | **最低**：8 GB（估算，仅运行客户端与内置 CoreML Silero VAD）<br>**推荐**：16 GB（多应用办公更充裕） |
| **可用磁盘空间（仅运行）** | **最低**：约 4 GB 以上（估算：含约 2.3 GB 模型权重与 Python 依赖）<br>**推荐**：10 GB 以上（估算：为模型缓存与会议录音留出余量） | **最低**：约 500 MB 以上（估算：客户端体积较小，内置 VAD 约 1.2 MB）<br>**推荐**：2 GB 以上（估算：用于保存本地会议录音与转写记录） |
| **运行所需软件** | Python 3.11+ 与 `mlx-audio[stt]`（模型首次运行自动下载约 2.3 GB） | 无需 Python 环境；只需可访问的 OpenAI 兼容 ASR 服务地址 |

- **运行与从源码构建的区别**：本仓库目前不提供预编译安装包，因此首次安装需要在本机从源码构建一次，编译完成后日常运行不再依赖 Xcode。**从源码构建**还需安装 Xcode 16+ 与 XcodeGen（`brew install xcodegen`），并额外预留约 15 GB 至 30 GB 可用磁盘空间（估算，用于 Xcode 本体及构建缓存）。
- **移动端简注（可选）**：iOS 客户端要求 **iOS 17.0+**，Apple Watch 伴侣应用要求 **watchOS 10.0+**。移动端不在手机本地运行大模型识别，因此需连接同一局域网下运行本机 MLX 服务的 Mac，或者连接自建 HTTPS ASR 服务；真机安装需通过 Mac 上的 Xcode 签名（在 Xcode 中编译模拟器还需安装对应的 iOS / watchOS Simulator Runtime）。

**Windows 11 与 Linux（Debian / Ubuntu、Fedora）** 的[桌面听写客户端](#windows--linux-桌面听写)均面向 AMD64 / ARM64，可用预编译便携包或在本机从源码构建。以下为选型建议，内存为估算值，ARM64 请先确认推理库是否提供对应架构的依赖包。

| 运行方式 | 建议配置 | 识别模型 |
| --- | --- | --- |
| 本机独显 | 16 GB 内存、8 GB 以上显存，支持 CUDA 或 ROCm 的 PyTorch | Transformers · Qwen3-ASR-1.7B（FP16） |
| 本机 CPU | 多核 CPU、8 GB 内存 | Qwen3-ASR 0.6B INT8（推荐），兼容 faster-whisper |
| 连接已有远端 ASR 服务 | 无需独显或本机 Python 环境 | 由兼容 OpenAI 的 HTTPS 服务提供 |

> CPU 实测（Debian 13、i5-13500H、4 线程）。9 条合成语音加静音、底噪共 11 条，Qwen3 平均耗时 1.31 秒，CER 3.41%，峰值 RSS 1,703 MiB。此前同机同语料 faster-whisper-small 平均 1.90 秒，CER 17.06%，峰值 RSS 837 MiB。两者热词均命中 5/6。

---

## 🤖 用你的 AI Agent 一键自动部署（推荐）

如果不熟悉 Xcode、Python 环境或命令行配置，直接把下面这段标准指令发给你的编程 Agent（如 **Claude Code**、**Codex**、**Cursor**、**Hermes** 等）。Agent 会先向你确认几个必要参数，然后自动完成克隆仓库、安装依赖、拉起本地或远端 ASR 服务、编译客户端并逐项验收。

> 💡 **使用方法**：打开你的 AI Agent，直接复制下方代码块中的完整指令发送即可。

```text
请帮我自动配置、构建并验收开源项目 Lingnan Voice Input（仓库地址：https://github.com/Xueheng-Li/lingnan-voice-input.git）。

在动手修改环境或安装任何依赖之前，请先用简洁的一轮提问向我确认以下 3 项最少参数：
1. 部署目标：Windows 11、Linux（Debian / Ubuntu、Fedora）或 macOS？请选择系统与架构。Mac 上只部署 macOS 桌面语音输入法（推荐，含 Apple Silicon 本地 MLX 离线服务），还是同时编译 iOS / watchOS 客户端（模拟器或真机）？
2. ASR 语音识别后端：
   - 选项 A（默认，推荐 Apple Silicon Mac）：在本机部署离线 MLX 服务（Qwen3-ASR-1.7B-8bit，监听 http://127.0.0.1:19527，首次需下载约 2.3 GB 权重）；
   - 选项 B：连接我已有的 OpenAI 兼容 ASR 服务（请我提供基础地址 Base URL，以及可选的 Bearer Token / API Key）。
   - 选项 C（Windows / Linux）：本机独显运行 Qwen3-ASR-1.7B（CUDA / ROCm），或用 CPU 运行 Qwen3-ASR 0.6B INT8。
3. Mac 可选扩展：是否需要配置 OpenAI 兼容 LLM 用于 AI 润色和会议纪要（若需要，请我提供 base_url、model 与 api_key）？是否需要部署可选的本地说话人识别服务（services/diarization）？

收到答复后，只执行所选平台的步骤。Windows / Linux 下，优先从本项目 GitHub Releases 下载对应系统和架构的客户端，按同一版本的 SHA256SUMS.txt 校验 SHA-256，通过后再解压。若暂无对应便携包或 glibc 不兼容，自动从源码构建 apps/desktop。需要源码时，若当前目录含 apps/desktop 则直接复用，否则克隆仓库。按 README.md 的“Windows / Linux 桌面听写”检查依赖和驱动，部署所选本地服务或配置远端 HTTPS 服务（令牌仅用 ASR_API_KEY）。验证模型、--self-check、--list-devices 和一条获准使用的 WAV，报告实测结果、系统权限、启动和更新方法。
Linux 下自动识别发行版（Debian/Ubuntu 用 apt，Fedora 用 dnf）和桌面协议（XDG_SESSION_TYPE / WAYLAND_DISPLAY），验收时在 Wayland 下列出我唯一需要亲手点的系统 Portal 授权（GlobalShortcuts / RemoteDesktop），在 X11 下直接使用 X11 自动上屏。

macOS 请按以下步骤全自动执行，并在每步自行排查常见依赖缺失（如 brew、xcodegen、Python 3.11+、ffmpeg 等）：
1. 克隆仓库到合适目录（例如 ~/lingnan-voice-input），并检查系统版本、Xcode 命令行工具与 xcodegen。
2. 如我选择了本地 MLX ASR 服务：
   - 准备 Python 3.11+ 环境，在 services/local-asr/ 安装 requirements.txt 与 "mlx-audio[stt]"；
   - 运行 ./start.sh 拉起服务，等待模型加载完成并实测 curl http://127.0.0.1:19527/v1/models 返回 HTTP 200；
   - 记下实际使用的 Python 路径与服务目录，写入 ~/.config/lingnan-voice-input/env 或在启动说明中配置好 LINGNAN_ASR_PYTHON 与 LINGNAN_ASR_DIR。
3. 如我提供了自定义 ASR 地址、Bearer Token 或 LLM 配置：
   - 依据根目录 .env.example 生成 ~/.config/lingnan-voice-input/env（绝不把真实密钥提交到 Git），并用 defaults 或启动提示引导填入 ASR 地址与令牌。
4. 构建 macOS 应用（apps/macos/）：
   - 运行 xcodegen generate；
   - 若本机有 Apple Development 签名证书则自动签名构建 Release 版并安装到 /Applications/Voice2Text.app，否则使用 ad-hoc 签名构建并说明如何授予「辅助功能」与「麦克风」权限。
5. 如我选择了 iOS 端（apps/ios/）：
   - 运行 xcodegen generate；
   - 默认在可用 iOS 模拟器上完成构建验证；若我要求真机安装，先帮我把 com.example.lingnanvoice 占位符替换为我指定的反向域名并提醒我在 Xcode 中选择我的 Apple Developer Team。
6. 最终自动验收（逐项实测并把结果汇报给我）：
   - 验证 ASR 服务 /v1/models 接口返回 HTTP 200 与有效模型名；
   - 在 services/local-asr 安装 requirements-test.txt 中的测试依赖，再运行 python -m pytest tests/ -v；
   - 确认 macOS 应用（及所选 iOS 目标）编译退出码为 0 且二进制产物存在；
   - 若已安装到 /Applications/Voice2Text.app，帮我启动应用并列出我唯一需要亲手点的系统权限（系统设置 > 隐私与安全 > 辅助功能 / 麦克风）。
```

---

## ✨ 核心特性

### macOS 菜单栏语音输入法与会议记录（`apps/macos`）

- **全局热键即按即说**：默认长按左 `Option` 键 0.35 秒开始听写，松开结束，菜单栏支持切换其他热键手势；录音过程中按 `Esc` 可随时取消本次输入。
- **Silero VAD 智能切段**：内置 FLOAT32 CoreML 版 Silero VAD 6.2.3，按自然停顿自动分段转写（支持切换能量法与调节 0.6s / 0.8s / 1.2s 静音时长）。
- **三种转写模式**：支持标准模式（Standard）、实时模式（Realtime）与混合近实时模式（Hybrid，光标处边说边显暂定文本，停顿后整句定稿）。
- **光标跟随与底部状态胶囊**：通过无障碍接口在后台线程追踪光标位置，在输入处呈现实时状态，并通过底部悬浮胶囊显示音量电平与状态。
- **落字安全保护与全文兜底**：检测前台应用切换与系统密码框（Secure Input），防误插并弹出回退复制卡片；整次听写结束后可将全文自动复制到剪贴板。
- **本地口语清理与热词偏置**：内置纯本地规则过滤语气词与单字口吃（`DisfluencyFilter`），并支持图形化维护专有名词热词库，通过 `context` / `prompt` 字段注入 ASR。
- **双流会议录音与纪要**：macOS 15+ 基于 `ScreenCaptureKit` 同时录制系统声音与麦克风（macOS 14 自动兼容双流混音），支持会议导出与可选 LLM 结构化纪要。

### iOS 端、自定义键盘与 Apple Watch（`apps/ios`）

- **五标签页主应用**：包含语音输入、待办、会议录音、语音备忘与设置，并附带思想日记时间线。
- **系统级语音键盘扩展**：在任意 iOS 应用中切换到自定义键盘，通过 App Group 与 Darwin Notification 联动主应用后台完成录音、转写与可选润色并回填文字。
- **会议录音与恢复**：支持后台分段录音、并行转写、崩溃恢复引擎与可选的说话人识别对齐。
- **Apple Watch 伴侣应用**：支持手表端快捷启动分频道录音、本地分块落盘并通过 `WatchConnectivity` 自动回传 iPhone 完成转写。

### 本地离线推理服务（`services/`）

- **Apple Silicon 本地 MLX ASR（`services/local-asr`）**：基于 `mlx-audio` 运行 `Qwen3-ASR-1.7B-8bit`，暴露 OpenAI 兼容 `/v1/audio/transcriptions`、`/v1/models` 与异步任务 `/v1/jobs`，内置防失控解码保护与热词注入。
- **可选本地说话人识别（`services/diarization`）**：基于 FastAPI 队列提供「先转写、后对齐」的说话人标签识别服务，不改写原始转写文本。

---

## 🏗️ 系统架构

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

更详细的设计与音频可靠性说明请参阅 [系统架构文档](docs/architecture.md)。

---

## 📂 项目目录结构

```text
lingnan-voice-input/
├── README.md                           # 中文主说明文档（含 AI Agent 自动部署指南）
├── README_EN.md                        # English README
├── LICENSE                             # MIT 许可证
├── .gitignore                          # Xcode / Swift / Python / 密钥 / 大权重忽略规则
├── .env.example                        # 统一环境变量与 LLM 配置模板
├── apps/
│   ├── desktop/                        # Windows / Linux 桌面听写客户端（Rust）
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
│   ├── local-asr/                      # 本地 ASR 服务（Apple Silicon MLX / Transformers / CPU，:19527）
│   │   ├── README.md
│   │   ├── requirements.txt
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

### 前置要求

- **macOS 客户端**：macOS 14.0+、Xcode 16+、[XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）
- **本地 MLX ASR 服务**：Apple Silicon Mac（M1 及以上，建议 16 GB 以上内存）、Python 3.11+
- **iOS / watchOS 客户端**：iOS 17.0+ / watchOS 10.0+、Xcode 16+

### 第一步：启动本地 Qwen3-ASR 服务

在 Apple Silicon Mac 上，使用内置的 MLX 服务即可零费用离线运行（默认监听 `http://127.0.0.1:19527`）：

```bash
git clone https://github.com/Xueheng-Li/lingnan-voice-input.git
cd lingnan-voice-input/services/local-asr

pip install -r requirements.txt
pip install "mlx-audio[stt]"

# 首次运行会自动下载 mlx-community/Qwen3-ASR-1.7B-8bit（约 2.3 GB）
# 如在国内网络环境下访问 HuggingFace 较慢，可先执行：export HF_ENDPOINT=https://hf-mirror.com
./start.sh

# 验证服务已就绪
curl http://127.0.0.1:19527/v1/models
```

如果你希望使用远端 GPU 服务器（vLLM）或带鉴权的 HTTPS 代理，请参阅 [ASR 服务部署与配置指南](docs/asr-service.md)。

### 第二步：编译并运行 macOS 客户端

```bash
cd apps/macos
xcodegen generate

# 方式 A：使用本地 Apple Development 证书签名构建（推荐，更新版本不丢权限）
xcodebuild -project Voice2Text.xcodeproj \
  -scheme Voice2Text \
  -configuration Release \
  build

# 方式 B：无 Apple Developer 证书时使用 ad-hoc 签名构建
xcodebuild -project Voice2Text.xcodeproj \
  -scheme Voice2Text \
  -configuration Debug \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  build
```

编译完成后，将生成的 `Voice2Text.app` 复制到 `/Applications` 并启动，然后按提示在 **系统设置 > 隐私与安全** 中授予两项必要权限：

1. **辅助功能（Accessibility）**：用于监听全局听写热键与模拟粘贴落字。
2. **麦克风（Microphone）**：用于录音。若使用会议系统声音录制，还需授予 **屏幕录制** 权限。

启动后，把光标放到任意输入框，长按左 `Option` 约 0.35 秒开始说话，松开后文字会自动插入光标位置。

### 第三步：可选配置 LLM（AI 润色与会议纪要）

语音听写本身不需要 LLM。如果需要开启文字润色、会议结构化纪要或语音备忘整理，可以复制配置模板并在其中填写任意 OpenAI 兼容接口信息，也可以直接在应用内的「LLM 设置」窗口填写：

```bash
mkdir -p ~/.config/lingnan-voice-input
cp .env.example ~/.config/lingnan-voice-input/env
# 编辑 ~/.config/lingnan-voice-input/env 中的 base_url、model、api_key
```

### 第四步：编译 iOS 与 watchOS 客户端（可选）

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

### Windows / Linux 桌面听写

从 [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases) 下载对应架构（x64 对应 `x86_64`，ARM64 对应 `arm64`）的 Windows `.zip` 或 Linux `.tar.gz`，按 `SHA256SUMS.txt` 校验后解压，无需安装 Rust 或 MSVC。Linux 包的 glibc 构建基线为 x64 2.35、ARM64 2.39，运行需 ALSA，图形界面还需 X11 或 Wayland 客户端库、libxkbcommon、fontconfig 和中文字体。

暂无对应便携包、glibc 不兼容或希望自行编译时，安装 Rust stable。Windows 使用 Visual Studio Build Tools 的“使用 C++ 的桌面开发”、对应架构的 MSVC 与 Windows SDK。Debian / Ubuntu 执行 `sudo apt install build-essential pkg-config libasound2-dev libsndfile1`，Fedora 执行 `sudo dnf install gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel libsndfile`。

从仓库根目录开始。本机识别需安装 uv，按[本地 ASR 服务说明](services/local-asr/README.md)将 `ASR_JOBS_DIR` 设在仓库外。以下以 CPU 为例。先将[模型包](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2)解压到用户主目录的 `.cache/lingnan/`，保留模型文件夹。

```sh
cd services/local-asr
uv venv --python 3.13
uv pip install -r requirements-base.txt
uv pip install "sherpa-onnx>=2.0.4"
uv run --no-project python server.py --backend sherpa
```

独显用户跳过最后两行，在同一环境安装匹配驱动的 CUDA / ROCm 版 PyTorch。确认 `torch.cuda.is_available()` 为真后，执行 `uv pip install "transformers>=5.27.1,<6"` 和 `uv run --no-project python server.py --backend transformers`。确认 `http://127.0.0.1:19527/v1/models` 返回模型名后，运行解压后的 `Voice2Text.exe` 或 `./lingnan-voice-desktop`。如从源码构建，另开终端从仓库根目录执行以下命令。

```sh
cd apps/desktop
cargo build --workspace --locked
cargo run --locked -- --self-check
cargo run --locked -- --list-devices
cargo run --locked
```

直连远端可跳过本地服务，启动客户端时加上 `--config client.json`（源码运行用 `cargo run --locked -- --config client.json`），按[客户端说明](apps/desktop/README.md)填写 HTTPS 地址与模型名，令牌可在「服务地址」中保存到系统凭据库，环境变量 `ASR_API_KEY` 优先。音频和启用的热词将发往该服务。

可用 `SHERPA_ASR_MODEL` 指定其他解压目录。兼容路径安装 `faster-whisper>=1.2.1`，使用 `--backend cpu` 和 `CPU_ASR_MODEL`（默认 `tiny`）。`/v1/models` 可查看已加载的模型名。

如需运行本地 ASR 单元测试，在 `services/local-asr` 下执行 `uv pip install -r requirements-test.txt`，再运行 `uv run --no-project python -m pytest tests/ -v`。

按 Ctrl+Shift+R 或终端空格切换听写。系统权限与常见问题见 [Windows 与 Linux 桌面听写配置指南](docs/windows-and-linux.md)。Windows 使用 WASAPI 采音，可在中文输入法开启时向经典 Edit 和经 UI Automation 核验的现代文本框尝试输入 Unicode 文字。目标进程完整性级别高于本程序、焦点位于密码框或核验失败时，请先检查是否已有文字写入，再按终端的 `c` 键手动复制。Wayland 的全局热键和自动粘贴分别需要 GlobalShortcuts 和 RemoteDesktop 授权，可从托盘或设置申请自动上屏。X11 使用原生热键和 XTest。X11 要求 AT-SPI 确认普通文本框和插入事件。Wayland 还会核验前台进程与剪贴板读取方。未确认落字时会显示核对卡片，撤下临时内容，原剪贴板可能清空。锁屏、锁定状态不明或已知密码框会阻止自动粘贴。部分应用不报告密码框或焦点，请核对光标位置，避免听写敏感信息。

---

## 🧪 运行测试

```bash
# 本地 MLX ASR 服务单元测试（无需 GPU 或真实模型权重）
(cd services/local-asr && python -m pip install -r requirements-test.txt && python -m pytest tests/ -v)

# 说话人识别服务单元测试
cd services/diarization && pytest tests/ -v
```

macOS 与 iOS 端均包含完整的 Swift Testing / XCTest 单元测试套件，生成 `.xcodeproj` 后可在 Xcode 中按 `Cmd + U` 或通过 `xcodebuild test` 执行。

---

## 📄 开源许可与致谢

- 本项目基于 [MIT License](LICENSE) 开源（Copyright (c) 2026 Xueheng Li）。
- 内置语音活动检测模型源自 [Silero VAD](https://github.com/snakers4/silero-vad)（MIT License，许可声明见 `shared/vad/LICENSE-silero-vad.txt`）。
- 语音识别推理基于 [Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR) 与 [mlx-audio](https://github.com/Blaizzy/mlx-audio)。
