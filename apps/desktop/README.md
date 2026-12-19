# Windows / Linux 客户端

[安装与首次听写](../../docs/windows-and-linux.md) · [本地 ASR 服务](../../services/local-asr/README.md)

客户端无需 WebView 或 Python，可连接本机或已有的语音识别服务。与 macOS 版一样，支持桌面听写和可选的 AI 文字润色。三端都支持双流会议录音与 AI 会议纪要。macOS 另有内置会议列表和可选的本地说话人识别对齐。

- `app/` 负责听写流程、设置窗口、听写卡片和命令行。
- `core/` 负责音频处理、切段、转写请求、口语清理和 AI 润色。
- `platform/` 负责麦克风、热键、托盘和文本输入。
- `packaging/` 提供 Debian 打包脚本和 RPM 规格文件，供[发布工作流](../../.github/workflows/release.yml)使用。

## 运行

**系统与架构**　Windows 10 / 11，或 Linux（内核 5.15+），x64 / ARM64。

- 本机独显识别：内存 8 GB 以上，建议 6 GB 以上显存。
- 本机 CPU 识别：内存 4 GB 以上（建议 8 GB）。
- 连接已有服务：内存 4 GB 以上。

[从源码构建](../../docs/windows-and-linux.md#从源码构建)后，在 `apps/desktop/target/release/` 目录执行以下命令。Windows 下请使用 `.\lingnan-voice-desktop.exe`。使用发行包时，Windows 换成下载的文件名，Linux 直接运行 `lingnan-voice-desktop`。

```sh
./lingnan-voice-desktop
./lingnan-voice-desktop --settings
./lingnan-voice-desktop --hotwords
./lingnan-voice-desktop --llm-settings
```

无参数时常驻。后三条命令分别打开「服务地址」「ASR 热词库」和「LLM 设置」窗口。Windows 同一会话只运行一个常驻实例，设置、检查、文件转写和定时录音可以单独启动。

### 检查音频与设备

```sh
./lingnan-voice-desktop --self-check
./lingnan-voice-desktop --dry-run --wav input.wav
./lingnan-voice-desktop --list-devices
```

前两种检查均离线运行，不启用麦克风、不请求识别服务、不改动剪贴板。两者都可指定单声道或双声道 PCM16 WAV，省略文件时使用合成信号。最后一条命令只列出输入设备。

### 转写文件或定时录音

```sh
./lingnan-voice-desktop --wav input.wav
./lingnan-voice-desktop --listen --seconds 8 --stdout
```

以上两条命令都将音频和启用的热词发给所选服务。第一条将文件转为 16 kHz 单声道音频并分段转写。第二条从麦克风录制 8 秒，定时录音必须指定 `--stdout`。正文只写入标准输出，重定向时请留意文件隐私。转写不完整或累计文本超过 16 MiB 时不输出残稿。

### Windows 命令行

双击程序无需终端。若要在 PowerShell 中使用交互按键并等待程序退出，请运行下列命令。等待离线检查结束时可将 `--terminal` 换成 `--self-check`。

```powershell
Start-Process .\lingnan-voice-desktop.exe -ArgumentList '--terminal' -NoNewWindow -Wait
```

在 cmd 中可用 `start /wait "" lingnan-voice-desktop.exe --terminal`。如需查看程序内置的项目 MIT 许可全文，把 `--terminal` 换成 `--license`。

## 控制与取消

默认按 `Ctrl+Shift+R` 开始或停止听写。可在「听写热键」中点「更改听写热键…」，保存后重启，或用 `--key K` 临时将末键改成 K。Windows 左键单击托盘麦克风切换听写，右键打开菜单，中键查看卡片。Linux 可直接使用托盘菜单。Windows 和 X11 在听写期间尝试注册全局 `Esc`，注册成功后可用它取消。快捷键冲突时，请从托盘选择「取消」。

Wayland 使用系统授权的切换键，已有绑定请在系统设置中修改。自动上屏另需辅助功能和键盘授权。拒绝或关闭后，可重新选择「授权自动上屏」。若系统允许持久授权，恢复令牌保存在 `$XDG_STATE_HOME/Voice2Text/remote-desktop.token`（默认位于 `~/.local/state/`）。桌面入口及权限设置见[安装指南](../../docs/windows-and-linux.md)。

在交互终端中，空格切换听写，`Esc` 取消，`q` 退出。支持按下和释放事件的 Linux 增强终端还可双击 F8 开始、单击停止，或按住 F9 说话、松开结束。短按 F9 可锁定录音，再按一次结束。

## 转写模式

在托盘的「转写模式」中选择分段节奏。默认使用「标准」。从启动麦克风到本次听写结束，模式暂时锁定。

| 模式 | 何时分段转写 |
| --- | --- |
| 标准 | 说完后按「静音时长」切段。能量法固定为 1.8 秒 |
| 实时 | 停顿 0.6 秒或累计说话约 3 秒 |
| 混合近实时 | 停顿 1.5 秒或累计说话约 9 秒 |

Windows 与 Linux 客户端只插入各段定稿。混合近实时模式不会在输入框中显示或回改临时文字。

## AI 文字润色（可选）

在「LLM 设置…」中填写兼容 OpenAI 的 API 地址、模型和 API Key，保存后勾选「默认使用 AI 润色」。基础地址会自动补齐 `/v1/chat/completions`。远端需使用 HTTPS，本机回环地址可用 HTTP。

开启后，标准模式的听写和文件转写会把各段文字发给所选的大语言模型服务。若启用口语清理，先清理再润色。少于 4 个字的短句直接保留。润色请求最长等待 15 秒。停止听写后会为自动上屏和复制预留时间。超时、服务出错或回复异常时保留润色前的文字。实时和混合近实时模式不润色。

优先读取环境变量 `LLM_API_KEY`。窗口中填写的密钥与地址绑定，保存在 Windows 凭据管理器或 Linux Secret Service 中。使用环境变量时，首次填写地址后请重启客户端。更换地址前请先移除或更新变量，保存后重启。可在「编辑 AI 润色模板…」中调整要求，保留 `{{TRANSCRIPT}}` 供程序填入转写文字。

## 双流会议录音与 AI 会议纪要

从托盘或 Linux 控制窗点「开始会议录音」，再点「停止会议录音」。内录不可用时只录麦克风。停止后按 45 秒分段，将录音和已启用的热词发给当前 ASR 服务。配置了 LLM 时，会议转写文字会自动发给该服务生成纪要，与听写润色开关无关。未配置或生成失败时仍导出逐字稿。

「打开会议记录文件夹」会打开 Windows 的 `%LOCALAPPDATA%\Voice2Text\meetings` 或 Linux 的 `$XDG_DATA_HOME/Voice2Text/meetings`（默认 `~/.local/share/Voice2Text/meetings`）。每次录音单独保存混音 `recording.wav` 和含时间戳的 `minutes.md`。桌面端完成后自动打开 Markdown 文件。

可用 `./lingnan-voice-desktop --meeting-wav mic.wav` 处理已有 PCM16 WAV，追加 `--meeting-system-wav system.wav` 可混入同步音轨。命令行只输出文件路径，不启动采集、自动上屏或打开文件。

## 卡片与复制

Windows 会逐段显示无法确认插入的文字，Linux 通常在结束时汇总显示。部分内容可能已经写入，请等文字显示完整后再核对。「全部复制」包含卡片内各段全文。鼠标悬停可暂停 20 秒倒计时。托盘「最近未插入的文字」在内存中保留最近 20 条，退出后清空。

- 图形界面可用时，终端 `c` 打开卡片。点击「复制」或「全部复制」才会写入剪贴板。
- 无图形界面时，终端 `c` 或托盘「复制最近未插入的文字」会合并复制最近记录，可能含敏感文字。要逐条核对，请在交互终端待命时按 `v`，用左右键选择，按 `c` 只复制当前条，`Esc` 收起。
- 「结束后复制全文到剪贴板」默认开启。仅在转写完整、输入结果明确且安全检查通过时自动复制。Linux 自动粘贴另会临时使用剪贴板，未确认写入或向系统 Firefox 粘贴后可能无法恢复原内容。
- Windows 的「停止监听后自动发送」默认关闭。启用后，输入成功且检查通过时会自动按回车，聊天应用可能直接发出消息。

录音中断时，已转写但未插入的文字可在卡片中核对，未提交的尾段可能丢失。主动取消会丢弃待处理内容。长段按 299 秒分批请求同步接口，停止超过 15 秒才返回的结果请手动核对。服务超时或限制更低时可能缺段。普通听写的麦克风录音不在客户端落盘，文件转写失败时可用原文件重试。

## 配置与热词

默认配置路径为 Windows 的 `%APPDATA%\Voice2Text\config.json` 或 Linux 的 `$XDG_CONFIG_HOME/Voice2Text/config.json`（默认 `~/.config/Voice2Text/config.json`）。客户端不读取仓库根目录的 `.env.example`。

只有常驻客户端在启动时检查本地识别服务。主地址为 `http://127.0.0.1:19527` 时检查 IPv4 回环，设为 `http://localhost:19527` 时还会检查 IPv6 回环 `[::1]`。端口已有服务时直接复用，未被占用时才尝试在后台启动 `server.py`。退出时只停止客户端自己启动的服务。

要指定位置，请在「ASR 服务地址设置…」的「本地 ASR 服务目录（可选）」填写含有 `server.py` 的可信目录的绝对路径，保存后重启客户端。该设置对应 `config.json` 的 `localAsrDir`。非空的环境变量 `LINGNAN_LOCAL_ASR_DIR` 优先于此设置。Linux 也支持以 `~/` 开头的路径。指定位置无效时会提示错误并停止查找。

两项都留空时，客户端按下表查找用户安装目录。只有从本仓库 `apps/desktop/target/debug` 运行的调试构建才会再尝试同一源码树的 `services/local-asr`。发布版不会在下载目录或其上级目录中搜索脚本。

| 平台 | 用户安装目录 | 日志和任务的默认父目录 |
|---|---|---|
| Windows | `%LOCALAPPDATA%\LingnanVoiceInput\local-asr` | `%LOCALAPPDATA%\LingnanVoiceInput` |
| Linux | `$XDG_DATA_HOME/Voice2Text/local-asr`，默认 `~/.local/share/Voice2Text/local-asr` | `$XDG_STATE_HOME/lingnan-voice-input`，默认 `~/.local/state/lingnan-voice-input` |

自动发现会跳过重定向的服务目录和脚本。Linux 还会检查所有者与写权限，若目录或脚本可由组内其他用户写入，请先检查安装位置与权限。启动日志为表中父目录下的 `local-asr.log`，任务默认保存在其 `jobs` 子目录。非空的 `ASR_JOBS_DIR` 可覆盖任务目录。

以下是首次测试远端时关闭热词的示例。请替换地址和模型名，保存为 `client.json` 后再用 `--config client.json` 启动。独立设置窗口可通过 `--settings --config client.json` 新建文件。

```json
{
  "asrBaseURL": "https://asr.example.com",
  "asrModel": "your-model-id",
  "hotwordEnabled": false
}
```

| 字段 | 默认值 | 用途 |
| --- | --- | --- |
| `hotkey` / `terminalGestures` | `R` / `true` | 组合键末尾字母、Linux 增强终端手势 |
| `preferredInputDeviceUID` | `null` | 默认设备，或指定 `--list-devices` 左列的标识 |
| `transcriptionMode` | `standard` | [转写模式](#转写模式)可选标准、实时（`realtime`）、混合近实时（`hybrid`） |
| `segmentationEngine` / `vadSilenceSeconds` | `silero` / `0.8` | 也可选 `energy`。标准模式 Silero 静音时长可选 0.6、0.8、1.2 秒 |
| `hotwordEnabled` / `hotwordRawText` | `true` / 内置词库 | 发送热词、词库内容。空字符串表示清空 |
| `removeDisfluencies` | `true` | 去除语气词和口吃 |
| `copyFullSessionToClipboardOnStop` | `true` | 结束后复制全文 |
| `autoSendAfterStopEnabled` | `false` | 自动按回车，仅 Windows |
| `asrBaseURL` | `http://127.0.0.1:19527` | 主服务基础地址 |
| `localAsrDir` | 自动查找 | 本机 `services/local-asr` 的绝对路径 |
| `asrModel` / `fallbackModel` | 均为 `Qwen3-ASR-1.7B` | 主、备用服务请求中的模型名 |
| `asrContext` / `fallbackContext` | 均为 `null` | 分别选择主、备用服务的热词字段 |
| `asrCredential` | `null` | 系统凭据引用，由设置窗口管理 |
| `aiRefineEnabled` | `false` | 标准模式默认使用 AI 润色 |
| `llmBaseURL` / `llmModel` | 空 | 大语言模型服务地址与模型名 |
| `llmCredential` | `null` | 系统凭据引用，由 LLM 设置窗口管理 |
| `aiRefineCustomTemplate` | 空 | 留空使用默认润色模板 |

保留 `diarizationBaseUrl` 和 `diarizationAutoIdentify` 以兼容已有配置。

启动和每次听写前读取配置。修改热键或增强终端手势后请重启。「编辑 ASR 热词库…」的勾选表示当前已启用热词。开关自动保存，改完词条请点「保存」。每行一个，常用的放在前面，最多保存 8192 个字素。关闭后不发送热词，口语清理仍会保护词库中的名称。

## 服务与凭据

`--endpoint` 覆盖主地址。仅 `localhost`、`127.0.0.1` 和 `[::1]` 可以使用 HTTP，其他地址需使用 HTTPS。客户端不跟随重定向。

主服务优先使用环境变量 `ASR_API_KEY`，包括用 `--endpoint` 指定的地址。清空访问令牌栏并保存只会移除已存凭据，环境变量仍然生效。更换地址前，请移除或更新该变量并重启客户端。

未设置 `ASR_API_KEY` 时，客户端从 Windows 凭据管理器或 Linux Secret Service 读取与保存地址绑定的令牌。没有为该地址保存令牌时，请求不带 `Authorization`。凭据失效时可从「ASR 服务地址设置…」重新填写或恢复默认。

热词开启且词库非空时，默认向上述三个本机地址发送 `context` 和 `prompt`，向其他地址只发送 `prompt`。服务明确支持扩展时可将对应的热词字段选项设为 `true`，设为 `false` 则只发 `prompt`。

### 备用服务

仅在显式指定 `--allow-fallback URL` 后，麦克风音频和启用的热词才可能发往备用服务。备用令牌只从 `ASR_FALLBACK_API_KEY` 读取。

使用默认本机主地址并指定备用服务时，可加 `--recover-local`。切换到备用服务时会尝试启动已安装的 `lingnan-local-asr.service`（Linux 用户服务）或 `LingnanLocalASR`（Windows）。客户端不会安装服务或请求提权。

## 可选的 Silero VAD

使用 Silero VAD 需另行准备 ONNX 模型和运行库。未加载 Silero 时按音量切段，标准模式静音 1.8 秒后切段。托盘显示实际方式和时长，子菜单保留首选项，下次听写时重试。

使用 [silero-vad 6.2.3](https://pypi.org/project/silero-vad/6.2.3/) wheel 中的 `silero_vad/data/silero_vad.onnx`（SHA-256 为 `1a153a22f4509e292a94e67d6f9b85e8deb25b4988682b7e174c65279d8788e3`）及匹配架构的 ONNX Runtime 1.23。分发模型时附带 [MIT 声明](../../shared/vad/LICENSE-silero-vad.txt)。

将 `silero_vad.onnx` 和 `onnxruntime.dll`（Windows）或 `libonnxruntime.so`（Linux）放在可执行文件旁，或分别用 `SILERO_MODEL` 和 `ORT_DYLIB_PATH` 指定可信的绝对路径。请使用受写入权限保护的目录。自动发现仅接受同目录普通文件，不搜索工作目录，不接受符号链接或 Windows 重解析点。

## 开发与测试

在 `apps/desktop` 目录执行。Windows 原生构建使用 SDK 的 `rc.exe`。交叉链接 MSVC 需 `llvm-rc`，GNU LLVM 还需 `llvm-cvtres`，传统 GNU 使用目标架构的 MinGW windres。

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked
cargo run --locked -- --gui-demo
```

`--gui-demo` 离线演示听写状态和卡片，不录音。实际模型测试需设置上文两个环境变量。Linux 旧库兼容性测试可另设 `ORT_OLD_DYLIB_PATH`。

```sh
cargo test --locked -p lingnan-core --test vad -- --ignored
cargo test --locked -p lingnan-voice-desktop --test cli invalid_runtime_cannot_deadlock -- --ignored
```

以下 Linux 专项需 Xvfb、私有 D-Bus、fontconfig 和中英文字体。GTK 专项另需在项目的 `.venv` 中提供 PyGObject 和 GTK 3。涉及真实编辑器和 Wayland 输入的测试须在独立的嵌套 KWin 会话中运行。

```sh
cargo test --locked -p lingnan-platform escape_under_caps_and_num_lock -- --ignored
cargo test --locked -p lingnan-platform isolated_keyboard_portal -- --ignored
VOICE2TEXT_GTK_PYTHON="$PWD/.venv/bin/python" cargo test --locked -p lingnan-platform existing_password_and_slow_entry -- --ignored
cargo test --locked -p lingnan-voice-desktop limited_fontconfig -- --ignored
cargo test --locked -p lingnan-voice-desktop --test gui -- --ignored
```
