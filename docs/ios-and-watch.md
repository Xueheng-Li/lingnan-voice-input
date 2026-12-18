# iOS、键盘扩展与 Apple Watch 编译配置指南

`apps/ios` 是一个多 Target Xcode 工程，通过 `XcodeGen` 从 `project.yml` 统一生成，包含以下三个核心 Target：

- `Voice2TextiOS`：iOS 主应用（语音输入、待办、会议录音、语音备忘、设置与思想日记）。
- `Voice2TextKeyboard`：iOS 自定义语音输入键盘扩展。
- `Voice2TextWatch`：watchOS 伴侣录音应用（支持 Apple Watch 快捷录音与分块回传）。

## 1. 模拟器构建（无需 Apple Developer 账号）

安装 Xcode 16+ 与 `xcodegen`（`brew install xcodegen`）后，直接运行：

```bash
cd apps/ios
xcodegen generate
xcodebuild -project Voice2TextiOS.xcodeproj \
  -scheme Voice2TextiOS \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  build
```

如果本机模拟器列表中是其他机型（例如 `iPhone 17 Pro`），先运行 `xcrun simctl list devices available` 查看可用名称再替换 `-destination`。

## 2. 真机部署前必须修改的标识符

开源版本中的所有 Bundle Identifier、App Group 与 iCloud Container 均使用 `com.example.lingnanvoice` 占位符。因为 Apple 要求 App Group 与 iCloud 容器在开发者账号下全局唯一，所以部署到真机前需要完成以下步骤：

1. 将你自己的反向域名（例如 `com.yourname.voiceinput`）替换掉 `apps/ios/` 下的占位符：
   - `com.example.lingnanvoice` -> 你的自定义前缀
   - `group.com.example.lingnanvoice` -> `group.<你的前缀>`
   - `iCloud.com.example.lingnanvoice.ios` -> `iCloud.<你的前缀>.ios`
2. 重新运行 `xcodegen generate` 生成 `.xcodeproj`。
3. 用 Xcode 打开 `apps/ios/Voice2TextiOS.xcodeproj`，在 `Voice2TextiOS`、`Voice2TextKeyboard`、`Voice2TextWatch` 三个 Target 的 **Signing & Capabilities** 页面中勾选 **Automatically manage signing** 并选择你自己的 Team。
4. 若你使用的是免费个人 Apple ID（非付费 Apple Developer Program），请在三个 Target 的 Capabilities 中移除 iCloud 能力，仅保留 App Groups 与基础签名。

## 3. 启用自定义语音键盘

真机安装完成后：

1. 打开 iPhone **设置 > 通用 > 键盘 > 键盘 > 添加新键盘**，选择应用提供的语音键盘。
2. 点击已添加的键盘，开启 **允许完全访问**（用于通过 App Group 与主应用通信）。
3. 首次使用前，打开主应用在「设置」页填入你的 ASR 服务地址（局域网 Mac 地址或自建 HTTPS 服务地址），然后点击测试连接确认畅通。

## 4. Apple Watch 伴侣应用

安装主应用后，可在 iPhone 的 **Watch** 应用中同步安装伴侣端。手表端支持单键进入频道选择页录制语音备忘或待办，录音会在本地分块落盘并通过 `WatchConnectivity` 传输回 iPhone 完成转写与整理。
