# Windows 与 Linux 桌面听写

Voice2Text 在 Windows 11 和 Linux 上提供桌面听写。把光标放在输入框里，按一下快捷键开始说话，再按一次结束。可以使用本机识别，也可以连接已有服务。这个客户端目前不含 Mac 版的会议录音、完整转写历史和 AI 润色。

## English quick start

1. Choose a transcription service. Start the [local ASR server](../services/local-asr/README.md) separately or use an existing HTTPS endpoint. Portable packages include the client only.
2. If [Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases) has a matching package, compare its SHA-256 with the same release’s `SHA256SUMS.txt` before extracting. Otherwise [build from source](#从源码构建). Open `Voice2Text.exe` on Windows or run `./lingnan-voice-desktop` on Linux.
3. Open **ASR 服务地址设置…** (service settings) from the tray. If you set `ASR_API_KEY`, it takes precedence even with a blank token field. Remove or update it and restart the client before switching services. Enter the base URL and expand **听写** (dictation) to set **模型名** (model ID). Your service receives audio and enabled hotwords. To turn hotwords off, open **编辑 ASR 热词库…**.
4. Allow microphone access. Linux needs AT-SPI for insertion. On Wayland, confirm your system shortcut and choose **授权自动上屏** to grant keyboard access separately. Full-text copying is on by default. Linux may also replace the clipboard during insertion.
5. Press `Ctrl+Shift+R` (or the assigned shortcut) to start and stop. If a card appears, check the text field first. Some words may already be there.

For a source build or local ASR, download **Source code** from the same release. Run the client build steps from the extracted repository root (the first command is `cd apps/desktop`) and the local server commands from `services/local-asr`.

## 1. 选择识别方式

便携包只含客户端。使用本机识别或自行编译客户端时，请从 [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases) 下载同版本的 **Source code** 并解压。

- **在本机识别**　按[本地 ASR 服务说明](../services/local-asr/README.md)在另一终端启动服务并保持运行。打开 `http://127.0.0.1:19527/v1/models`，记下 `data` 中的模型名。例如使用 sherpa-onnx 时会看到 `Qwen3-ASR-0.6B-int8`。
- **连接已有服务**　准备兼容 OpenAI 语音转写接口的 HTTPS 基础地址、模型名和所需的访问令牌。无需安装 Python 或下载模型。局域网内另一台电脑的服务也需使用 HTTPS。

## 2. 获取与校验客户端

客户端面向 x64 和 ARM64。如所选版本在 [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases) 提供便携包，下载对应文件和同版本的 `SHA256SUMS.txt`。没有合适的包或系统不兼容时，可[从源码构建](#从源码构建)。

| 系统 | x64 | ARM64 |
| --- | --- | --- |
| Windows 11 | `Voice2Text-windows-x86_64.zip` | `Voice2Text-windows-arm64.zip` |
| Linux | `Voice2Text-linux-x86_64.tar.gz` | `Voice2Text-linux-arm64.tar.gz` |

在下载目录计算 SHA-256。以下以 x64 为例，ARM64 请替换文件名。

**Windows PowerShell**

```powershell
Get-FileHash .\Voice2Text-windows-x86_64.zip -Algorithm SHA256
```

**Linux**

```sh
sha256sum Voice2Text-linux-x86_64.tar.gz
```

与清单中同名文件的校验值逐位比对，字母大小写均可。确认一致后再解压。使用便携包无需安装 Rust 或 MSVC。若不一致，请停止使用该文件，核对版本和下载来源。

Linux 需要 ALSA、X11 或 Wayland 客户端库、libxkbcommon、fontconfig 和中文字体。构建环境中的 glibc 版本为 x64 2.35、ARM64 2.39，供判断兼容性时参考。

## 3. 启动与设置

- **Windows**　双击 `Voice2Text.exe`，右键单击通知区域的麦克风。找不到时先看「显示隐藏的图标」。
- **Linux**　在解压目录运行 `./lingnan-voice-desktop`。有图形界面、没有托盘和交互终端时，会打开「听写控制」窗口，关闭它会退出程序。

如果设置过环境变量 `ASR_API_KEY`，即使访问令牌栏留空，客户端仍会优先使用该变量。更换主服务地址前，请先移除或更新该变量并重启客户端。

打开「ASR 服务地址设置…」。本机默认地址是 `http://127.0.0.1:19527`。远端请填基础地址，客户端会自动拼接接口路径。展开「听写」，在「模型名」中填写服务提供的名称，点「保存」。如需令牌，可在同一窗口填写并保存到系统凭据库。

也可以用 `--settings` 单独打开图形设置。命令行与配置文件详见[客户端说明](../apps/desktop/README.md)。

## 4. 权限与第一次听写

**录音与热词**　允许客户端访问麦克风。录音和启用的热词会发给所选服务。热词默认开启，可在「编辑 ASR 热词库…」中关闭。编辑词条时每行一个，常用的放在前面。

**快捷键**　Windows 和 X11 默认使用 `Ctrl+Shift+R`。Wayland 请在系统全局快捷键授权窗口（GlobalShortcuts）中确认按键，以实际绑定为准。

**Linux 自动上屏**　X11 和 Wayland 都需要辅助功能（AT-SPI）识别可编辑的文本框。Wayland 还需在托盘或设置中点「授权自动上屏」，按系统提示授予键盘权限（RemoteDesktop）。「启用系统辅助功能」会更改整个桌面的设置，其他辅助应用也能访问控件信息。刚启用后请重新打开编辑器。如果桌面不支持授权或暂时不想开启，可从托盘开始听写，再从卡片复制。

**剪贴板**　「结束后复制全文到剪贴板」默认开启，符合条件时会替换原有内容，可在托盘关闭。Linux 自动粘贴也可能临时使用剪贴板，即使关闭全文复制，原内容仍可能丢失。请先保存重要内容。

**试说一句**　把光标放在普通文本框中，按一次快捷键，说「今天下午三点开会」，再按一次结束。先看输入框。如果出现听写卡片，请核对后再复制，只补缺少的部分。关闭卡片后，可从托盘「最近未插入的文字」找回最近 20 条，退出程序后清空。

## 常见问题

| 现象 | 做法 |
| --- | --- |
| 按快捷键没有反应 | 从托盘点「开始听写」，检查按键冲突。Wayland 已绑定的快捷键请在系统设置中修改。 |
| 没有识别结果 | 检查麦克风权限和输入音量，确认服务已启动、地址和模型名正确。转写中断时只能找回已取得的文字，客户端没有可供重放的麦克风录音。 |
| 有结果，输入框里却没有文字 | 先换普通编辑器。锁屏、密码框、权限较高的 Windows 窗口或无法确认焦点时可能无法自动输入。部分应用不报告输入框类型，请确认光标位置，避免听写敏感内容。Linux 再检查辅助功能和 Wayland 键盘授权。在 GNOME 文本编辑器中先取消选区。 |
| 卡片上有「全部复制」 | 它会复制各段全文，可能包含已输入的部分。请先核对输入框。 |
| 剪贴板内容变了 | 检查全文复制开关。Linux 临时粘贴给系统 Firefox 或未能确认写入时，原内容可能无法恢复。 |
| 看不到托盘、录音浮窗或中文 | 检查桌面是否支持托盘图标。纯 Wayland 环境可能没有录音浮窗，卡片位置由桌面决定。Windows 可安装简体中文补充字体，Debian / Ubuntu 可安装 `fonts-noto-cjk`，安装后重启客户端。 |

**添加 Linux 桌面入口**　将可执行文件放入桌面会话的 `PATH`，或把 [lingnan-voice-input.desktop](../apps/desktop/lingnan-voice-input.desktop) 的 `Exec` 改为绝对路径。把桌面文件复制到 `$XDG_DATA_HOME/applications/`（默认 `~/.local/share/applications/`），保留原文件名。解压时不会自动安装。

**更新客户端**　退出常驻程序，校验新版文件后替换，保留自己的配置和模型。

## 从源码构建

安装 Rust stable，并按系统准备编译环境。

- **Windows**　在 Visual Studio Build Tools 中勾选「使用 C++ 的桌面开发」，安装对应架构的 MSVC 和 Windows SDK。
- **Debian / Ubuntu**　执行 `sudo apt install build-essential pkg-config libasound2-dev`。
- **Fedora**　执行 `sudo dnf install gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel`。

从含 `apps/desktop` 的仓库根目录执行以下命令。自检通过后，最后一行启动客户端。

```sh
cd apps/desktop
cargo build --workspace --release --locked
cargo run --release --locked -- --self-check
cargo run --release --locked
```

编译产物在 `target/release/` 下。Windows 的文件名为 `lingnan-voice-desktop.exe`，Linux 为 `lingnan-voice-desktop`。
