# Voice2Text 桌面核心（Phase 1）

行为对照见 [RFC](../../docs/cross-platform-phase1-rfc.md)。工作区中 `core` 负责配置、文本、音频、ASR 与会话，`platform` 提供系统接口，`app` 连接 CLI、托盘与有界采集队列。无需 WebView 或 Python。

## 运行

使用 Rust stable。在 Debian / Ubuntu 安装 `build-essential pkg-config libasound2-dev`，Fedora 安装 `gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel`，Windows 使用本机 MSVC 工具链与 Windows SDK。以下命令在 `apps/desktop` 执行。

```sh
cargo build --workspace --locked
cargo run --locked -- --self-check
cargo run --locked -- --list-devices
cargo run --locked -- --wav /path/to/input.wav --dry-run
cargo run --locked -- --wav /path/to/input.wav
cargo run --locked -- --listen --seconds 8 --stdout
cargo run --locked -- --config /path/to/config.json
```

- `--self-check` 与 `--dry-run` 均离线执行，默认使用内存合成信号，可带 PCM16 单 / 双声道 WAV。不会启动麦克风、请求 ASR 或操作剪贴板。
- `--wav` 单独使用时读取本地文件，转成 16 kHz 单声道，逐段请求已运行的 ASR，标准输出只写清理后的全文。默认端点为 `http://127.0.0.1:19527`。要完全离线听写，需先运行已备好权重的 [本地服务](../../services/local-asr/README.md)。`--listen --seconds 8 --stdout` 用于虚拟麦验收，只向标准输出交付全文。两种模式的标准输出均含敏感内容。
- 无参数进入托盘模式。终端空格切换、Esc 取消、q 退出。系统组合键默认 Ctrl+Shift+R，`--key K` 可改末键，Wayland 以 Portal 实际授权为准。Linux 通过托盘菜单操作，Windows 托盘左键切换、右键取消、中键复制未插入文字。无法确认左右按放时只提供切换。
- 终端按 c 明确复制最近未插入的文字（最多 20 段，包含安全输入段）。待命时按 v 查看回退卡片，左右键选择，c 只复制当前条，Esc 收起。仅显式查看时在交互终端的备用屏幕显示正文。
- `--endpoint` 覆盖主端点。只有麦克风会话显式指定 `--allow-fallback URL` 才允许向备用端点发送录音和热词。远端只接受 HTTPS，禁用重定向。令牌分别从进程环境 `ASR_API_KEY`、`ASR_FALLBACK_API_KEY` 读取，不写入配置。

可选 JSON 配置在启动时读取，省略热词文本使用 macOS 种子，显式空串保持清空。关闭注入仍保护词库名称。支持 `standard`、`realtime`、`hybrid`，切段引擎可选 `silero` 或 `energy`。标准 Silero 静音时长可选 0.6、0.8、1.2 秒。设备 UID 取自 `--list-devices` 左列。

```json
{
  "transcriptionMode": "standard",
  "segmentationEngine": "silero",
  "vadSilenceSeconds": 0.8,
  "hotwordEnabled": true,
  "hotwordRawText": "岭南、Claude Code",
  "removeDisfluencies": true,
  "aiRefineEnabled": false,
  "autoSendAfterStopEnabled": false,
  "copyFullSessionToClipboardOnStop": true,
  "preferredInputDeviceUID": null,
  "asrBaseURL": "http://127.0.0.1:19527"
}
```

## Silero 6.2.3

设置 `ORT_DYLIB_PATH` 为可信 ONNX Runtime 1.23 动态库的绝对路径，`SILERO_MODEL` 为 [silero-vad 6.2.3](https://pypi.org/project/silero-vad/6.2.3/) wheel 内 `silero_vad/data/silero_vad.onnx` 的绝对路径。SHA-256 为 `1a153a22f4509e292a94e67d6f9b85e8deb25b4988682b7e174c65279d8788e3`。不自动下载，缺失或失败时本次回退能量法。分发模型时附带 [MIT 声明](../../shared/vad/LICENSE-silero-vad.txt)。

```sh
cargo fmt --all --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked
# 仅在已设置以上两个变量时运行实际模型对照
cargo test --locked -p lingnan-core --test vad onnx_reference -- --ignored
```

## 待独立复核的边界

- 已迁移的入口为终端状态胶囊、回退卡片和托盘基础控制。原版浮窗、光标圆点、动画、完整菜单、全局 Esc、长按和多击事件源及 46 张快照仍待实现或验收。三击临时转标准及 AI 降级已有核心测试，尚未接入 LLM、历史或会议。
- Linux 通过 Portal 或原生 X11 绑定热键。Portal 无键盘注入权限，X11 焦点也不能证明密码框、输入法状态和目标已读取剪贴板。当前 Linux 统一手动复制。XTest 适配器和串行临时粘贴恢复协议已分离，未接入可验证全部格式、所有权与读取方的原生通道。未知安全状态与安全输入都排除在会话末自动复制之外。
- Windows 使用 WASAPI、RegisterHotKey、进程令牌完整性比较和 Unicode SendInput，仅考虑可验证的 Win32 Edit。其他控件、焦点不明、IME 无法确认或部分写入转卡片。Windows 双架构仍需实机验证。
- 音频以 512 样本为决策单位，能量回退也使用该帧长，与 Swift 的原生 tap 和轮询调度存在时间粒度差异。无法验证编辑范围时混合模式只提交定稿。流中断、超时或队列溢出时终止并提示不完整。自动重建设备、恢复会话、自动拉起本地服务、系统密钥存储、完整音频语料对照及发行包均待后续工作。
