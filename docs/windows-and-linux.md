# Windows 与 Linux 桌面听写配置指南

`apps/desktop` 是一个 Rust 工作区，支持 Windows 11 和 Linux（Debian / Ubuntu、Fedora）的 AMD64 与 ARM64 架构，包含以下三个模块。

- `core` 负责音频切段、请求语音识别服务（ASR）和整理转写文本。
- `platform` 负责麦克风采集、全局热键和向当前输入框写入文字。
- `app` 提供系统托盘、设置窗口、热词库和命令行入口。

## 1. 使用预编译便携包

从 [GitHub Releases](https://github.com/Xueheng-Li/lingnan-voice-input/releases) 下载对应系统和架构的压缩包（x64 选 `x86_64`，ARM64 选 `arm64`），按同一版本的 `SHA256SUMS.txt` 核对 SHA-256 后解压。无需安装 Rust 或 MSVC。

- **Windows** 解压 `.zip` 后双击 `Voice2Text.exe`，麦克风图标可能在任务栏的「显示隐藏的图标」内。
- **Linux** 解压 `.tar.gz` 后运行 `./lingnan-voice-desktop`。x64 和 ARM64 的 glibc 构建基线分别为 2.35 和 2.39。运行需要 ALSA，图形界面还需要 X11 或 Wayland 客户端库、libxkbcommon、fontconfig 和中文字体。

## 2. 从源码构建

如果暂无对应便携包或系统的 glibc 版本不兼容，可在本机安装 Rust stable，按系统准备编译环境。

- **Windows** 在 Visual Studio Build Tools 中勾选「使用 C++ 的桌面开发」，安装对应架构的 MSVC 和 Windows SDK。
- **Debian / Ubuntu** 执行 `sudo apt install build-essential pkg-config libasound2-dev`。
- **Fedora** 执行 `sudo dnf install gcc gcc-c++ pkgconf-pkg-config alsa-lib-devel`。

在仓库根目录运行以下命令，完成离线自检后启动客户端。

```bash
cd apps/desktop
cargo build --release --locked
cargo run --release --locked -- --self-check
cargo run --release --locked
```

## 3. 首次听写与系统权限

1. 启动[本地 ASR 服务](../services/local-asr/README.md)（默认地址 `http://127.0.0.1:19527`），或从托盘打开「ASR 服务地址设置…」，填写远端 HTTPS 服务地址和模型名。便携包只包含客户端。
2. 允许客户端访问麦克风。Linux 自动上屏需要 AT-SPI 辅助功能。Wayland 下还需通过系统弹窗授权全局快捷键（GlobalShortcuts），并在托盘或设置中点击「授权自动上屏」申请键盘权限（RemoteDesktop）。
3. 将光标放在可编辑的文本框内，按 `Ctrl+Shift+R` 开始听写，再按一次停止。Wayland 下以系统实际授权的快捷键为准。

## 4. 常见问题

- **按快捷键没有反应？** 先从托盘启动听写，检查快捷键是否冲突。Linux 桌面入口与快捷键配置见[客户端说明](../apps/desktop/README.md#wayland-快捷键与桌面入口)。
- **识别结果没有写入输入框？** 密码框、权限高于客户端的 Windows 窗口或无法确认焦点的控件会限制自动输入。请先核对已有文字，再从「最近未插入的文字」中复制缺少的内容，避免重复粘贴。
