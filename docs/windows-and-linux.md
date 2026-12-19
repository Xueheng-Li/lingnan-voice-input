# Windows 与 Linux 桌面听写

Windows / Linux 客户端支持本机识别，也可以连接已有的语音识别服务。把光标放在输入框里，按一下快捷键开始说话，再按一次结束。与 Mac 版一样，可按需开启 AI 文字润色。三端都支持双流会议录音与 AI 会议纪要。Mac 版另有内置会议列表与可选的本地说话人识别对齐。

## 下载安装（推荐）

**系统与架构**　Windows 10 / 11，或 Linux（内核 5.15+），x64 / ARM64。

- 本机独显识别：内存 8 GB 以上，建议 6 GB 以上显存。
- 本机 CPU 识别：内存 4 GB 以上（建议 8 GB）。
- 连接已有服务：内存 4 GB 以上。

打开 [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases)，根据下表选一个安装包，和同版本的 `SHA256SUMS.txt` 一起存入空文件夹。安装包只含听写客户端，识别服务可在本机单独运行，也可用已有的服务。

| 系统 | Intel / AMD 64 位（x64） | ARM64 |
| --- | --- | --- |
| Windows | `Voice2Text-windows-x86_64.exe` | `Voice2Text-windows-arm64.exe` |
| Debian / Ubuntu | `_amd64.deb` | `_arm64.deb` |
| Fedora / RHEL | `.x86_64.rpm` | `.aarch64.rpm` |

Windows 在「设置 → 系统 → 系统信息」查看系统类型。Linux 用 `uname -m` 查看架构，`x86_64` 对应 x64，`aarch64` 对应 ARM64。RPM 在 Fedora 构建，较早的发行版可能缺少所需版本的系统库。

### Windows

在下载目录打开 PowerShell，核对文件名和 SHA-256。显示 `True` 后双击 `.exe` 即可运行，无需解压。

```powershell
$file = Get-Item .\Voice2Text-windows-*.exe
$hash = (Get-FileHash $file -Algorithm SHA256).Hash
(Get-Content .\SHA256SUMS.txt) -contains "$hash  $($file.Name)"
```

### Linux

在下载目录中校验已下载的包。看到对应文件名和 `OK` 后，再按发行版选一条安装命令。

```sh
sha256sum --ignore-missing -c SHA256SUMS.txt
```

- **Debian / Ubuntu**　`sudo apt install ./voice2text_*.deb`
- **Fedora / RHEL**　`sudo dnf install ./voice2text-*.rpm`

校验不符时请勿运行或安装。请重新下载同一版本的安装包与清单。

## 选择识别方式

- **在本机识别**　按[本地 ASR 服务说明](../services/local-asr/README.md)安装依赖并准备模型，记下 `services/local-asr` 的绝对路径。
- **连接已有服务**　准备兼容 OpenAI 语音转写接口的 HTTPS 基础地址、模型名和所需的访问令牌。无需安装 Python 或下载模型。局域网内另一台电脑的服务也需使用 HTTPS。

## 启动与设置

- **Windows**　双击下载的 `.exe`，右键单击通知区域的麦克风。找不到时先看「显示隐藏的图标」。
- **Linux**　在应用菜单中打开 Voice2Text，或运行 `lingnan-voice-desktop`。有图形界面、没有托盘和交互终端时，会打开「听写控制」窗口，关闭它会退出程序。

只有常驻客户端在启动时检查本地识别服务。主地址为 `http://127.0.0.1:19527` 时检查 IPv4 回环，设为 `http://localhost:19527` 时还会检查 IPv6 回环 `[::1]`。端口已有服务时直接复用，未被占用时才尝试在后台启动 `server.py`。退出时只停止客户端自己启动的服务。

要指定位置，请在「ASR 服务地址设置…」的「本地 ASR 服务目录（可选）」填写含有 `server.py` 的可信目录的绝对路径，保存后重启客户端。该设置对应 `config.json` 的 `localAsrDir`。非空的环境变量 `LINGNAN_LOCAL_ASR_DIR` 优先于此设置。Linux 也支持以 `~/` 开头的路径。指定位置无效时会提示错误并停止查找。

两项都留空时，客户端按下表查找用户安装目录。只有从本仓库 `apps/desktop/target/debug` 运行的调试构建才会再尝试同一源码树的 `services/local-asr`。发布版不会在下载目录或其上级目录中搜索脚本。

| 平台 | 用户安装目录 | 日志和任务的默认父目录 |
|---|---|---|
| Windows | `%LOCALAPPDATA%\LingnanVoiceInput\local-asr` | `%LOCALAPPDATA%\LingnanVoiceInput` |
| Linux | `$XDG_DATA_HOME/Voice2Text/local-asr`，默认 `~/.local/share/Voice2Text/local-asr` | `$XDG_STATE_HOME/lingnan-voice-input`，默认 `~/.local/state/lingnan-voice-input` |

自动发现会跳过重定向的服务目录和脚本。Linux 还会检查所有者与写权限，若目录或脚本可由组内其他用户写入，请先检查安装位置与权限。启动日志为表中父目录下的 `local-asr.log`，任务默认保存在其 `jobs` 子目录。非空的 `ASR_JOBS_DIR` 可覆盖任务目录。

服务就绪后，打开 `http://127.0.0.1:19527/v1/models` 查看模型名，例如 `Qwen3-ASR-0.6B-int8`。

如果设置过环境变量 `ASR_API_KEY`，即使访问令牌栏留空，客户端仍会优先使用该变量。更换主服务地址前，请先移除或更新该变量并重启客户端。

打开「ASR 服务地址设置…」。本机默认地址是 `http://127.0.0.1:19527`。远端请填基础地址，客户端会自动拼接接口路径。展开「听写」，在「模型名」中填写服务提供的名称，点「保存」。如需令牌，可在同一窗口填写并保存到系统凭据库。

也可以用 `--settings` 单独打开图形设置。命令行与配置文件详见[客户端说明](../apps/desktop/README.md)。

## 权限与第一次听写

**录音与热词**　允许客户端访问麦克风。录音和启用的热词会发给所选服务。热词默认开启，可在「编辑 ASR 热词库…」中关闭。编辑词条时每行一个，常用的放在前面。

**快捷键**　Windows 和 X11 默认使用 `Ctrl+Shift+R`。Wayland 请在系统全局快捷键授权窗口（GlobalShortcuts）中确认按键，以实际绑定为准。

**Linux 自动上屏**　X11 和 Wayland 都需要辅助功能（AT-SPI）识别可编辑的文本框。Wayland 还需在托盘或设置中点「授权自动上屏」，按系统提示授予键盘权限（RemoteDesktop）。「启用系统辅助功能」会更改整个桌面的设置，其他辅助应用也能访问控件信息。刚启用后请重新打开编辑器。如果桌面不支持授权或暂时不想开启，可从托盘开始听写，再从卡片复制。

**剪贴板**　「结束后复制全文到剪贴板」默认开启，符合条件时会替换原有内容，可在托盘关闭。Linux 自动粘贴也可能临时使用剪贴板，即使关闭全文复制，原内容仍可能丢失。请先保存重要内容。

**试说一句**　把光标放在普通文本框中，按一次快捷键，说「今天下午三点开会」，再按一次结束。先看输入框。如果出现听写卡片，请核对后再复制，只补缺少的部分。关闭卡片后，可从托盘「最近未插入的文字」找回最近 20 条，退出程序后清空。

## AI 文字润色（可选）

打开托盘或「听写控制」中的「LLM 设置…」，填写兼容 OpenAI 的 API 地址、模型和 API Key。远端需使用 HTTPS，本机回环地址可用 HTTP。保存后勾选「默认使用 AI 润色」。

开启后，标准模式会把转写文字发往你选择的大语言模型服务，即使语音识别在本机运行。实时和混合近实时模式不润色。服务超时或返回异常时，保留润色前的文字。

密钥保存在 Windows 凭据管理器或 Linux Secret Service 中，配置文件只保存凭据引用。环境变量 `LLM_API_KEY` 优先。使用该变量时，首次填写地址后请重启客户端。更换地址前请先移除或更新变量，保存后重启。

## 双流会议录音与 AI 会议纪要

征得参会者同意后，从托盘或 Linux「听写控制」点「开始会议录音」。Windows 通过 WASAPI 录制默认输出，Linux 依次尝试 PipeWire 的 `pw-record` 和 PulseAudio 的 `parec`。内录不可用时只录麦克风，请留意状态提示。会议录音与听写不能同时进行。

点「停止会议录音」后，客户端保存混音 `recording.wav`，把音频和启用的热词发给当前 ASR 服务。配置了 LLM 后，逐字稿会发给该服务生成纪要，即使听写润色已关闭。未配置或生成失败时保留逐字稿。完成后自动打开 `minutes.md`，也可点「打开会议记录文件夹」查看录音和 Markdown 文件。

## 更新客户端

退出常驻程序，下载新版并重新校验。Windows 用新文件替换旧文件，Linux 再执行对应的安装命令。原有配置与本地模型可以保留。

## 常见问题

| 现象 | 做法 |
| --- | --- |
| 按快捷键没有反应 | 从托盘点「开始听写」，检查按键冲突。Wayland 已绑定的快捷键请在系统设置中修改。 |
| 没有识别结果 | 检查麦克风权限和输入音量，确认服务已启动、地址和模型名正确。转写中断时只能找回已取得的文字，普通听写不保存麦克风录音。 |
| 有结果，输入框里却没有文字 | 先换普通编辑器。锁屏、密码框、权限较高的 Windows 窗口或无法确认焦点时可能无法自动输入。部分应用不报告输入框类型，请确认光标位置，避免听写敏感内容。Linux 再检查辅助功能和 Wayland 键盘授权。在 GNOME 文本编辑器中先取消选区。 |
| 卡片上有「全部复制」 | 它会复制各段全文，可能包含已输入的部分。请先核对输入框。 |
| 剪贴板内容变了 | 检查全文复制开关。Linux 临时粘贴给系统 Firefox 或未能确认写入时，原内容可能无法恢复。 |
| 看不到托盘、录音浮窗或中文 | 检查桌面是否支持托盘图标。纯 Wayland 环境可能没有录音浮窗，卡片位置由桌面决定。Windows 可安装简体中文补充字体，Debian / Ubuntu 可安装 `fonts-noto-cjk`，安装后重启客户端。 |

## 从源码构建

安装 Rust stable，并按系统准备编译环境。

- **Windows**　在 Visual Studio Build Tools 中勾选「使用 C++ 的桌面开发」，安装对应架构的 MSVC 和 Windows SDK。
- **Debian / Ubuntu**　执行 `sudo apt install build-essential pkg-config libasound2-dev`。
- **Fedora**　执行 `sudo dnf install gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel`。

从含 `apps/desktop` 的仓库根目录执行以下命令。

```sh
cd apps/desktop
cargo build --release --locked
cargo run --release --locked -- --self-check
```

编译产物在 `target/release/` 下。Windows 的文件名为 `lingnan-voice-desktop.exe`，Linux 为 `lingnan-voice-desktop`。

Linux 运行时需要 ALSA、X11 或 Wayland 客户端库、libxkbcommon、fontconfig 和中文字体。

**添加 Linux 桌面入口**　如需从应用菜单启动自行构建的程序，把 [lingnan-voice-input.desktop](../apps/desktop/lingnan-voice-input.desktop) 的 `Exec` 改为可执行文件的绝对路径。把桌面文件复制到 `$XDG_DATA_HOME/applications/`（默认 `~/.local/share/applications/`），保留原文件名。
