# Voice2Text 桌面核心（Phase 1）

菜单和窗口逐项见 [macOS 对照表](MACOS-PARITY.md)，行为对照见 [RFC](../../docs/cross-platform-phase1-rfc.md)。工作区中 `core` 负责配置、文本、音频、ASR 与会话，`platform` 提供系统接口，`app` 连接 CLI、托盘与有界采集队列。无需 WebView 或 Python。

## 运行

从 [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases) 下载对应架构（x64 / ARM64）的 Windows `.zip` 或 Linux `.tar.gz`，按 `SHA256SUMS.txt` 校验后解压，运行 `Voice2Text.exe` 或 `./lingnan-voice-desktop`，无需安装 Rust 或 MSVC。Linux 包的 glibc 构建基线为 x64 2.35、ARM64 2.39，运行需 ALSA，图形依赖见下文。

暂无对应便携包、glibc 不兼容或希望从源码构建时，使用 Rust stable。在 Debian / Ubuntu 安装 `build-essential pkg-config libasound2-dev`，Fedora 安装 `gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel`，Windows 使用本机 MSVC 工具链与 Windows SDK。以下命令在 `apps/desktop` 执行。

Windows 原生构建需要 SDK 中的 `rc.exe`。交叉链接 MSVC 需要 LLVM 的 `llvm-rc`，GNU LLVM 使用 `llvm-rc` 和 `llvm-cvtres`，传统 GNU 使用目标架构的 MinGW windres。Windows 原生测试检查最终 EXE 的七幅图标、图标组及产品版本资源。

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

- Windows 双击可执行文件即可启动 Voice2Text，任务栏通知区域的麦克风可能位于「显示隐藏的图标」内。右键打开「ASR 服务地址设置…」或「编辑 ASR 热词库…」，关闭窗口仍在后台运行。同一 Windows 会话只启动一个常驻实例，重复双击时提示已有实例。独立设置窗、文件处理、检查和定时录音可单独运行。
- Windows 源码构建的默认文件名是 `lingnan-voice-desktop.exe`，可重命名为 `Voice2Text.exe`。无参启动和独立图形入口（包括附加 `--config`）不主动附加父控制台。命令行检查、文件等参数尝试连接父控制台，保留文件、管道和 NUL 重定向。以下示例请按实际文件名替换。交互式 cmd 使用 `start /wait "" lingnan-voice-desktop.exe --terminal`，PowerShell 使用 `Start-Process .\lingnan-voice-desktop.exe -ArgumentList '--terminal' -NoNewWindow -Wait`。等待离线检查结束时可把 `--terminal` 换成 `--self-check`。
- `--gui-demo` 约 16 秒，离线展示准备麦克风、模拟电平、识别、完成、右下角示例卡片、取消、空结果和失败。仅点击「复制」会改动剪贴板。录屏前请用示例卡片检查位置和字体，真实听写时卡片会显示私密正文。示例不会写入最近记录。
- `--settings` 与 `--hotwords` 可单独使用，也可从托盘进入。每行一个词条，编辑或删除相应行后点「保存」。重新读取配置时经核心去重并按端点能力发送 `context` / `prompt`。后端模型名对应客户端请求的 model，实际推理引擎由服务进程选择。命令行指定的地址优先。保存后的地址、模型、分段方式、口语清理、热词等从下次会话开始生效。更改热键或增强终端手势后重启客户端。设置了 `ASR_API_KEY` 时更换基础地址也需要重启，以免将现有令牌意外发给其他服务。
- 图形界面使用 winit、egui 和 softbuffer 软件绘制，动态加载 Linux 显示库。构建与常规测试不依赖 GPU、桌面会话、GTK 或 WebView。Linux 图形运行需要桌面常用的 X11 或 Wayland 客户端库、libxkbcommon、fontconfig 和中文字体，例如 Debian 的 `fonts-noto-cjk`。Windows 选用系统微软雅黑或宋体。纯英文 Windows 请先安装简体中文补充字体。
- Windows 和 X11 在底部显示录音状态，Wayland 优先借助 XWayland 显示浮窗。纯 Wayland 录音期间只更新托盘与终端，停止后可显示回退卡片，位置由合成器决定。无显示服务时使用终端回退。
- Windows 为未插入或无法确认的段落逐段显示全文卡片。遇到迟到结果或异常收尾时，全文卡片会替换本次已显示的分段卡片和对应历史。若有部分文字可能已写入，请先核对再补齐。本次会话不会自动重发该段、按回车或复制全文。Linux 在听写结束后将未交付内容汇总为一张全文卡片，部分成功时请先核对已插入的文字。异常中断保留已转写的未交付文字供手动核对，主动取消则丢弃。卡片悬停暂停 20 秒倒计时。托盘「最近未插入的文字」只保留进程内最近 20 条。开启「结束后复制全文到剪贴板」时，只有转写完整、投递结果明确且停止时复核通过才会自动复制。会话中出现密码框、提权或安全状态不明时禁止自动复制。
- `--self-check` 与 `--dry-run` 均离线执行，默认使用内存合成信号，可带 PCM16 单 / 双声道 WAV。不会启动麦克风、请求 ASR 或操作剪贴板。
- `--wav` 单独使用时读取本地文件，转成 16 kHz 单声道，逐段请求已运行的 ASR，标准输出只写清理后的全文。默认端点为 `http://127.0.0.1:19527`。要完全离线听写，需先运行已备好权重的 [本地服务](../../services/local-asr/README.md)。`--listen --seconds 8 --stdout` 用于虚拟麦验收，只向标准输出交付全文。定时录音必须显式指定 `--stdout`，避免录完退出时丢失私密卡片。两种模式的标准输出均含敏感内容，单次文件或听写累计文本超过 16 MiB 时停止，标准输出不交付残稿。
- 无参数进入托盘模式。交互式终端内空格切换、Esc 取消、q 退出，Windows 请按上文加 `--terminal`。系统组合键默认 Ctrl+Shift+R，`--key K` 可改末键，Wayland 以 Portal 实际授权为准。Linux 通过托盘菜单操作，Windows 托盘左键切换、右键打开菜单（含取消）、中键查看未插入文字。Windows 与原生 X11 在会话期间尝试注册全局 Esc，冲突时使用托盘或终端取消。Wayland 仅使用 Portal 授权的切换。Linux 有图形界面但没有托盘和终端时会打开控制窗口，可切换听写、取消、查看卡片、打开设置或退出。关闭该窗口会退出程序。仅有热键时拒绝起录，失去最后一个交付入口时停止录音。Windows 在 Explorer 暂不可用时保留进程和已有卡片，等待托盘恢复后再接受新会话。X11 根据当前修饰键映射为主热键和 Esc 注册相同的锁定键组合。
- Linux 具备按放事件的增强终端还支持 F8 双击启动、三击请求本次标准模式润色，监听中单击停止。F9 按下启动，短按锁定，再按放停止，按满 350 ms 后释放结束。组合键撤销或按住期间 Esc 取消后，须先松开 F9 再等待 400 ms。终端 p 也能请求本次润色。未配置 LLM 时降级为原文并提示。
- 图形界面下，终端 c、托盘「最近未插入的文字（N）」和 Windows 托盘中键均打开卡片，核对范围并点击卡片的复制按钮才写入剪贴板。待命时按 v 查看回退卡片。图形界面不可用时，托盘禁用设置和热词项，Windows 中键停用。托盘「复制最近未插入的文字（N）」和终端 c 明确复制最近未插入的文字（最多 20 段，包含安全输入段），v 在交互终端的备用屏幕显示正文，左右键选择，c 只复制当前条，Esc 收起。复制失败时保留卡片，可重试或手动选择。
- `--endpoint` 覆盖主端点。只有麦克风会话显式指定 `--allow-fallback URL` 才允许向备用端点发送录音和热词。远端只接受 HTTPS，禁用重定向。主端点优先使用环境变量 `ASR_API_KEY`，否则使用设置窗口保存到系统凭据库的令牌（Windows 凭据管理器或 Linux Secret Service），仅限保存时的地址。配置中只有引用。凭据失效时仍可从托盘或控制窗口打开服务地址设置，重新填写令牌或恢复默认。凭据校验失败会阻止起录。备用端点仅从 `ASR_FALLBACK_API_KEY` 读取。主备模型名独立配置。回环服务默认同时发送 context 和 prompt，非回环服务默认仅发送 prompt。只有端点确认支持扩展时才将其对应的 asrContext 或 fallbackContext 设为 true。关闭热词后两个字段均省略。
- 仅对默认本地主地址，可在授权备用端点时额外指定 `--recover-local`。切换到备用时并行请求系统启动已安装的用户服务 `lingnan-local-asr.service`（Linux）或 `LingnanLocalASR`（Windows），不安装服务或请求提权。服务不存在或权限不足时提示，仍会探测主线路。

默认配置为 Linux 下的 `$XDG_CONFIG_HOME/Voice2Text/config.json`（未设置时使用 `~/.config`）或 Windows 下的 `%APPDATA%\Voice2Text\config.json`。命令行 `--config` 优先，可在设置窗口首次保存时创建。启动和每次听写开始时读取 JSON，`--key` 和 `--endpoint` 覆盖对应选项。省略热词文本使用 macOS 种子，显式空串保持清空。关闭注入仍保护词库名称。标准模式为 `standard`。配置文件仍识别 `realtime`、`hybrid` 的分段时序，完整实时和混合交互待移植。切段引擎可选 `silero` 或 `energy`。标准 Silero 静音时长可选 0.6、0.8、1.2 秒。设备 UID 取自 `--list-devices` 左列。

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

## Wayland 快捷键与桌面入口

将 `lingnan-voice-desktop` 放入桌面会话的 `PATH`，或将 `Exec` 改为可执行文件的绝对路径。将 [lingnan-voice-input.desktop](lingnan-voice-input.desktop) 放入 `$XDG_DATA_HOME/applications/`（默认 `~/.local/share/applications/`）或系统应用目录。保留已有启动脚本时，`Exec` 可继续指向该脚本。[Portal Registry](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.host.portal.Registry.html) 要求 AppID 与桌面文件去掉 `.desktop` 后的名称匹配。Debian 13 的 xdg-desktop-portal 1.20.3 接受 `lingnan-voice-input`，无需改成反向域名。ashpd 0.12 的 AppID 校验要求分段名称，因此客户端通过同一条 zbus 连接直接调用 `Registry.Register`。

GlobalShortcuts 和 RemoteDesktop 共享注册。注册、创建会话、后续请求与信号绑定到同一个 D-Bus 服务实例。服务更换后重新注册，正常会话使用随机令牌。老版本缺少 Registry 或找不到桌面入口时仍尝试授权。为兼容 [KDE 6.3.5 的空 AppID 回退规则](https://github.com/KDE/xdg-desktop-portal-kde/blob/v6.3.5/src/session.h#L186-L189)，仅在这类回退路径中将热键会话令牌固定为 `lingnan_voice_input`。启动时优先复用系统已保存的 `toggle`，仅在缺失时用配置的组合键申请绑定。要更改已有绑定，请在系统设置中修改。旧版生成的 `token_ashpd_*` 项不会自动删除，清理前请核对所属应用。

## Silero 6.2.3

托盘一级菜单显示实际切段方式和静音时长。选择 Silero 但缺少模型或运行库时，标准模式显示「切段方式：能量法（Silero 回退）」和「静音时长：1.8 秒」。子菜单中的勾选保留你的 Silero 偏好，下次听写时会重试。

可将可信的 `silero_vad.onnx` 和对应架构的 `onnxruntime.dll`（Windows）或 `libonnxruntime.so`（Linux）放在可执行文件所在目录。只在你信任且有写入权限控制的安装目录使用此功能。程序不会搜索工作目录。自动发现只接受同目录的普通文件，拒绝符号链接与 Windows 重解析点。Windows 对动态库依赖限定 DLL 所在目录和 System32。也可以手动设置绝对路径，分别覆盖上述文件。设置 `ORT_DYLIB_PATH` 为可信 ONNX Runtime 1.23 动态库的绝对路径，`SILERO_MODEL` 为 [silero-vad 6.2.3](https://pypi.org/project/silero-vad/6.2.3/) wheel 内 `silero_vad/data/silero_vad.onnx` 的绝对路径。SHA-256 为 `1a153a22f4509e292a94e67d6f9b85e8deb25b4988682b7e174c65279d8788e3`。不自动下载，缺失或失败时本次回退能量法。分发模型时附带 [MIT 声明](../../shared/vad/LICENSE-silero-vad.txt)。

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
# 私有 D-Bus 模拟 Portal。GTK 专项另需 xvfb-run 和带 PyGObject / GTK 3 的项目内 Python 环境
cargo test --locked -p lingnan-platform isolated_keyboard_portal -- --ignored
VOICE2TEXT_GTK_PYTHON="$PWD/.venv/bin/python" cargo test --locked -p lingnan-platform existing_password_and_slow_entry -- --ignored
cargo test --locked -p lingnan-voice-desktop --test gui -- --ignored
```

## Windows 录音时钟

同一 WASAPI 流在连续交付积压包时可能出现单包时间戳倒退。仅当两次回调相隔不超过半个包且至多 5 毫秒、倒退不超过一个包且至多 20 毫秒、整包在停止前抵达时，客户端保留原始样本顺序并暂时沿用上一时间戳。连续倒退或时间偏差达到 100 毫秒时仍停止录音并提示音频时钟不连续。可通过 `--terminal` 查看具体错误。

## 待独立复核的边界

- 胶囊、卡片按原版尺寸和时序使用不透明深色底，设置与热词使用独立窗口，热词开关即时保存，正文草稿单独保存。保存时截取前 8192 字。菜单按最近条数与热词偏置动态更新，服务地址有本地和 HTTPS 示例预设及接口预览。焦点变化卡片不采集目标应用名称。光标圆点、系统材质与动效、系统级左右修饰键手势及 46 张快照仍待实现或验收。尚未接入 LLM、历史或会议。
- Wayland 热键使用 GlobalShortcuts。点击托盘或设置中的「授权自动上屏」可单独申请 RemoteDesktop 键盘权限。若系统允许持久授权，客户端将恢复令牌保存在 `$XDG_STATE_HOME/Voice2Text/remote-desktop.token`（默认 `~/.local/state/Voice2Text/`）。服务断开后有可用令牌时会有限重试，不重发旧按键。拒绝或主动关闭会话后请手动重新授权。X11 使用原生热键、窗口焦点与进程复核以及 XTest。
- Linux 通过 freedesktop 和 GNOME ScreenSaver 检查锁屏状态，并核对当前会话的 systemd-logind `LockedHint`。任一来源报告锁定时禁止自动上屏。无法连接系统总线、查询 logind 会话或订阅锁屏事件时，客户端暂停自动上屏并重试。收到 `Lock` 信号、锁屏状态变化或服务更换时，此前的焦点失效。
- Linux 自动上屏要求 AT-SPI 确认当前焦点是可写文本控件。密码框、锁屏、终端、仅有窗口信息或无法确认控件角色时请手动复制。Wayland 还要求有效的 RemoteDesktop 授权。打开「ASR 服务地址设置…」，在「Wayland 自动上屏」旁检查辅助功能状态。若未启用，点击「启用系统辅助功能」可为整个桌面开启 AT-SPI，其他辅助应用也可访问控件信息。键盘授权及令牌恢复不会更改此设置。将光标放到编辑器中，若仍未检测到可写控件，请重新打开 Kate 或 Firefox。
- 系统安装的 Kate、KWrite 还通过 KWin 6 临时脚本复核活动窗口的进程号和窗口 ID，随后卸载脚本。脚本不读取标题或正文。若 KWin 与 Wayland 对端 PID 不同，还要核对同用户、系统启动器、直接父子关系和两端的 D-Bus 进程描述符。Qt 可能同步等待粘贴完成，等待期间用 KWin 和焦点、锁屏事件复核，完成后再查询原控件。
- 单席位 Wayland data-control 通过 `/proc` 核对目标进程的管道读端。X11、XWayland 通过 XRes 核对焦点和读取进程。无法识别最终读取者时不向合成器提供正文。此时 GNOME 文本编辑器可通过 AT-SPI EditableText 直接在光标处插入，需核对应用总线进程、控件、选区和插入回执。为保留撤销历史，选中任何内容（包括全选）时不会定向替换，请取消选区后再听写或手动复制。其他应用请手动复制。
- 临时剪贴板自派发起最多提供 1.1 秒。确认成功要求目标进程单次读取，且同一控件在交付期间报告匹配的插入事件。仅取走字节、重复读取或后续改写都不能确认。GNOME 文本编辑器和系统 Firefox 还核对光标和字符总数。Firefox 在停止提供正文后继续观察 400 毫秒。替换全选内容时若仅报告差异，客户端只用上次已确认的整段听写在内存中核对未报告的部分，焦点变化、其他修改或下一次尝试会使上次凭据失效。不主动读取控件正文。
- AT-SPI 没有粘贴操作 ID，无法区分交付期间发生且持续保留的完全相同的独立修改与粘贴，也无法追踪观察期后的改写。目标已读取但尚未确认时，请核对全文卡片，避免重复粘贴。后续新段仍可尝试。
- 未派发或已确认且仍持有临时剪贴板时才尝试恢复快照。为避免浏览器延迟读到旧内容，系统 Firefox 派发后即使已确认也不恢复，剪贴板可能清空。派发后未确认时撤下临时内容并禁用本次收尾自动复制。请先保存重要的剪贴板内容。超过 16 MiB、64 种格式或需 X11 INCR 时跳过粘贴。多张卡片中只要有一段可能已输入，整批及对应行都会提示核对。「全部复制」依然按顺序包含各段全文。
- Windows 使用 WASAPI、RegisterHotKey 和 Unicode SendInput，支持开启中文输入法。发送前复核当前输入桌面、前台窗口、焦点和进程完整性。经典 Edit 检查密码及只读状态、选区和长度上限，在内存中核对输入结果。现代控件通过 UI Automation 核验焦点、密码和可写状态。现代记事本的 `RichEditD2DPT` 需要可核验的选区起点，每批最多发送 8 个 Unicode 标量值，遇到 ASCII 标点提前结束该批。每批确认已输入的完整前缀后再发下一批，核验失败即停止。输入后再次核对焦点元素及光标位移，用 `FindText` 在新输入范围内匹配本段文字，不取回控件正文。控件不支持选区或匹配、光标位置超出核验范围或超过 2 秒未确认时，仍可能已写入文字。长文本可能在系统接收按键后继续显示，请等文字显示完整再切换窗口。目标进程完整性级别高于本程序、密码框或安全状态不明时仅可手动复制。
- 音频以 512 样本为决策单位，能量回退也使用该帧长，与 Swift 的原生 tap 和轮询调度存在时间粒度差异。无法验证编辑范围时混合模式只提交定稿。仅默认设备改变时尝试重建采集流，确认新回调时间连续后恢复。恢复期间以旧流末帧计时，在首块确认前停止时，间隔达到 100 ms 即中止并丢弃尾音，间隔更短时尾段也只供手动核对。设备失效、断流 1.8 秒、权限错误、时间戳断裂或溢出时终止，撤销在途请求并丢弃未提交尾段。停止时先发布采样截止时刻，跨界输入块在重采样前按完整设备帧裁剪。自动段的焦点检查与停止重叠时转手动核对。阻塞的驱动调用不能强制终止，已结束的会话拒收迟到结果。
- 本地 VAD 活动会延后静音提示，不会单独触发 ASR 线路切换。手动停止或文件结束时，对未获 VAD 确认的尾段，忽略首尾数字静音后逐帧检查稳定低自相关噪声，末尾不足一帧的样本也纳入检查。短于两帧时比较前后两半，每半至少需要 192 个样本。请复核轻声长元音与变化较大的环境噪声。
- 连续录音接近 300 秒时提醒，跨过默认同步上限时按 299 秒分批，保留余音与检测器状态。未自动上传到异步任务接口。端点自定义更低限制或处理长段超时时仍可能缺段。文件模式分块读取，出错保留原文件供重试。麦克风会话不落盘，无法重放丢失的录音。
- 每段识别的 HTTP 预算为音频时长的 2.5 倍，向上取整至秒，最少 20 秒、最多 60 秒，包含请求内的重试。停止后 15 秒内允许自动落字。超过该窗口仍会等待识别完成，迟到结果汇入本次全文卡片，供手动核对。服务返回非 eos 的 stopped 时作为残稿保留供手动核对，文件模式报错且不输出全文。完整音频语料对照及发行包待后续工作。
