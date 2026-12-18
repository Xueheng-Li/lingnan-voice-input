# Voice2Text 桌面核心（Phase 1）

行为对照见 [RFC](../../docs/cross-platform-phase1-rfc.md)。工作区中 `core` 负责配置、文本、音频、ASR 与会话，`platform` 提供系统接口，`app` 连接 CLI、托盘与有界采集队列。无需 WebView 或 Python。

## 运行

使用 Rust stable。在 Debian / Ubuntu 安装 `build-essential pkg-config libasound2-dev`，Fedora 安装 `gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel`，Windows 使用本机 MSVC 工具链与 Windows SDK。以下命令在 `apps/desktop` 执行。

```sh
cargo build --workspace --locked
cargo run --locked -- --self-check
cargo run --locked -- --gui-demo
cargo run --locked -- --settings
cargo run --locked -- --hotwords
cargo run --locked -- --list-devices
cargo run --locked -- --wav /path/to/input.wav --dry-run
cargo run --locked -- --wav /path/to/input.wav
cargo run --locked -- --listen --seconds 8 --stdout
cargo run --locked -- --config /path/to/config.json
```

- `--gui-demo` 约 16 秒，离线展示准备麦克风、模拟电平、识别、完成、右下角示例卡片、取消、空结果和失败。仅点击「复制」会改动剪贴板。录屏前请用示例卡片检查位置和字体，真实听写时卡片会显示私密正文。托盘「演示听写胶囊」只演示状态，不把示例放进最近记录。
- `--settings` 与 `--hotwords` 可单独使用，也可从托盘进入。每行一个词条，编辑或删除相应行后点「保存」。重新读取配置时经核心去重并按端点能力发送 `context` / `prompt`。后端模型名对应客户端请求的 model，实际推理引擎由服务进程选择。命令行指定的地址优先。保存后的地址、模型、分段方式、口语清理、热词等从下次会话开始生效。更改热键或增强终端手势后重启客户端。设置了 `ASR_API_KEY` 时更换基础地址也需要重启，以免将现有令牌意外发给其他服务。
- 图形界面使用 winit、egui 和 softbuffer 软件绘制，动态加载 Linux 显示库。构建与常规测试不依赖 GPU、桌面会话、GTK 或 WebView。Linux 图形运行需要桌面常用的 X11 或 Wayland 客户端库、libxkbcommon、fontconfig 和中文字体，例如 Debian 的 `fonts-noto-cjk`。Windows 选用系统微软雅黑或宋体。纯英文 Windows 请先安装简体中文补充字体。
- Windows 和 X11 在底部显示录音状态，落字失败后自动弹出卡片。点击「复制」或逐段复制，点「关闭」收起，悬停暂停 20 秒倒计时。连续追加时保留可见批次全部段落，关闭后托盘「最近未插入的文字」可重开最近 20 段，仅保留在进程内。会话中出现安全输入、提权或无法确认安全状态时，禁止整次会话结束时自动写入剪贴板。Wayland 优先借助 XWayland 显示浮窗，热键仍走 Portal。没有 XWayland 时，合成器控制位置和焦点，真实听写只更新托盘与终端，用户主动打开卡片。没有显示服务时使用终端回退。
- `--self-check` 与 `--dry-run` 均离线执行，默认使用内存合成信号，可带 PCM16 单 / 双声道 WAV。不会启动麦克风、请求 ASR 或操作剪贴板。
- `--wav` 单独使用时读取本地文件，转成 16 kHz 单声道，逐段请求已运行的 ASR，标准输出只写清理后的全文。默认端点为 `http://127.0.0.1:19527`。要完全离线听写，需先运行已备好权重的 [本地服务](../../services/local-asr/README.md)。`--listen --seconds 8 --stdout` 用于虚拟麦验收，只向标准输出交付全文。定时录音必须显式指定 `--stdout`，避免录完退出时丢失私密卡片。两种模式的标准输出均含敏感内容，单次文件或听写累计文本超过 16 MiB 时停止，标准输出不交付残稿。
- 无参数进入托盘模式。终端空格切换、Esc 取消、q 退出。系统组合键默认 Ctrl+Shift+R，`--key K` 可改末键，Wayland 以 Portal 实际授权为准。Linux 通过托盘菜单操作，Windows 托盘左键切换、右键打开菜单（含取消）、中键查看未插入文字。Windows 与原生 X11 在会话期间尝试注册全局 Esc，冲突时使用托盘或终端取消。Wayland 仅使用 Portal 授权的切换。交互模式要求可用的托盘或终端来手动取字。仅有热键时拒绝起录，失去最后一个交付入口时停止录音并退出。X11 根据当前修饰键映射为主热键和 Esc 注册相同的锁定键组合。
- 具备按放事件的增强终端还支持 F8 双击启动、三击请求本次标准模式润色，监听中单击停止。F9 按下启动，短按锁定，再按放停止，按满 350 ms 后释放结束。组合键撤销或按住期间 Esc 取消后，须先松开 F9 再等待 400 ms。终端 p 和 Linux 托盘也能请求本次润色。未配置 LLM 时降级为原文并提示。
- 图形界面下，终端 c、托盘复制菜单和 Windows 托盘中键均打开卡片，核对范围并点击卡片的复制按钮才写入剪贴板。待命时按 v 查看回退卡片。无图形界面时，终端 c 明确复制最近未插入的文字（最多 20 段，包含安全输入段），v 在交互终端的备用屏幕显示正文，左右键选择，c 只复制当前条，Esc 收起。复制失败时保留卡片，可重试或手动选择。
- `--endpoint` 覆盖主端点。只有麦克风会话显式指定 `--allow-fallback URL` 才允许向备用端点发送录音和热词。远端只接受 HTTPS，禁用重定向。令牌分别从进程环境 `ASR_API_KEY`、`ASR_FALLBACK_API_KEY` 读取，不写入配置。主备模型名独立配置。回环服务默认同时发送 context 和 prompt，非回环服务默认仅发送 prompt。只有端点确认支持扩展时才将其对应的 asrContext 或 fallbackContext 设为 true。关闭热词后两个字段均省略。
- 仅对默认本地主地址，可在授权备用端点时额外指定 `--recover-local`。切换到备用时并行请求系统启动已安装的用户服务 `lingnan-local-asr.service`（Linux）或 `LingnanLocalASR`（Windows），不安装服务或请求提权。服务不存在或权限不足时提示，仍会探测主线路。

默认配置为 Linux 下的 `$XDG_CONFIG_HOME/Voice2Text/config.json`（未设置时使用 `~/.config`）或 Windows 下的 `%APPDATA%\Voice2Text\config.json`。命令行 `--config` 优先，可在设置窗口首次保存时创建。启动和每次听写开始时读取 JSON，`--key` 和 `--endpoint` 覆盖对应选项。省略热词文本使用 macOS 种子，显式空串保持清空。关闭注入仍保护词库名称。支持 `standard`、`realtime`、`hybrid`，切段引擎可选 `silero` 或 `energy`。标准 Silero 静音时长可选 0.6、0.8、1.2 秒。设备 UID 取自 `--list-devices` 左列。

```json
{
  "hotkey": "R",
  "terminalGestures": true,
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
  "asrBaseURL": "http://127.0.0.1:19527",
  "asrModel": "Qwen3-ASR-1.7B",
  "fallbackModel": "Qwen3-ASR-1.7B",
  "asrContext": null,
  "fallbackContext": null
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
# Linux 缺库、错库和恢复，另可指定 ORT_OLD_DYLIB_PATH 测试不兼容旧库
cargo test --locked -p lingnan-voice-desktop --test cli invalid_runtime_cannot_deadlock -- --ignored
# Linux 需将 Xvfb 放入 PATH。测试自行启动隔离显示服务器
cargo test --locked -p lingnan-platform escape_under_caps_and_num_lock -- --ignored
cargo test --locked -p lingnan-voice-desktop --test gui -- --ignored
```

## 待独立复核的边界

- 胶囊、卡片按原版尺寸和时序使用不透明深色底，设置与热词合并为两个标签页。焦点变化卡片不采集目标应用名称。光标圆点、系统材质与动效、动态菜单（条数、空记录、热词勾选）、地址预设及预览、系统级左右修饰键手势及 46 张快照仍待实现或验收。热词开关需点击「保存」，保留编辑原文，注入时截取前 8192 字。尚未接入 LLM、历史或会议。
- Linux 通过 Portal 或原生 X11 绑定热键。Portal 无键盘注入权限，X11 焦点也不能证明密码框、输入法状态和目标已读取剪贴板。当前 Linux 统一手动复制。XTest 适配器和串行临时粘贴恢复协议已分离，未接入可验证全部格式、所有权与读取方的原生通道。未知安全状态与安全输入都排除在会话末自动复制之外。
- Windows 使用 WASAPI、RegisterHotKey、进程令牌完整性比较和 Unicode SendInput，仅考虑可验证的 Win32 Edit。按 UTF-16 选区与控件长度上限预检，输入后在内存中核对控件全文，不持久化控件内容。其他控件、焦点不明、IME 无法确认或部分写入转卡片。事件发出后无法确认成功或 2 秒内未完成时保留全文，提示核对已写入前缀，禁自动重发、发送与复制。Windows 双架构仍需实机验证。
- 音频以 512 样本为决策单位，能量回退也使用该帧长，与 Swift 的原生 tap 和轮询调度存在时间粒度差异。无法验证编辑范围时混合模式只提交定稿。仅默认设备改变时尝试重建采集流，确认新回调时间连续后恢复。恢复期间以旧流末帧计时，在首块确认前停止时，间隔达到 100 ms 即中止并丢弃尾音，间隔更短时尾段也只供手动核对。设备失效、断流 1.8 秒、权限错误、时间戳断裂或溢出时终止，撤销在途请求并丢弃未提交尾段。停止时先发布采样截止时刻，跨界输入块在重采样前按完整设备帧裁剪。自动段的焦点检查与停止重叠时转手动核对。阻塞的驱动调用不能强制终止，已结束的会话拒收迟到结果。
- 本地 VAD 活动会延后静音提示，不会单独触发 ASR 线路切换。手动停止或文件结束时，仅在已连续观察到至少 2 秒低电平、低自相关稳定噪声，且尾段未获 VAD 确认时，过滤与该底噪相符的短预留音频。请复核轻声长元音与变化较大的环境噪声。
- 连续录音接近 300 秒时提醒，跨过默认同步上限时按 299 秒分批，保留余音与检测器状态。未自动上传到异步任务接口。端点自定义更低限制或处理长段超时时仍可能缺段。文件模式分块读取，出错保留原文件供重试。麦克风会话不落盘，无法重放丢失的录音。
- 在途请求最多排空 12 秒，手动尾段实时模式单次 8 秒，其他模式单次 10 秒。在 12 秒预算内能容纳第二次完整请求的可恢复错误，等待 0.5 秒后再试一次。停止后总期限 15 秒。服务返回非 eos 的 stopped 时作为残稿保留供手动核对，文件模式报错且不输出全文。系统密钥存储、完整音频语料对照及发行包待后续工作。
