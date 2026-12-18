# Voice2Text 托盘核对表

依据 `e05ac78` 的 [project.yml](../macos/project.yml)、[Info.plist](../macos/Voice2Text/Info.plist) 和 [Voice2TextApp.swift](../macos/Voice2Text/Voice2TextApp.swift) 中的 buildStatusMenu、updateIcon、menuBarIcon。产品名和普通提示均为 Voice2Text，LSUIElement 常驻。待命 mic，录音 mic.badge.plus 优先于处理中 ellipsis.message，恢复中 mic.badge.xmark。Windows 与 Linux 共用自绘对应图形。AI sparkles 和会议 record.circle 留待 Phase 2。

每行代表原菜单的一个分隔组。✓ 表示按偏好显示勾选，互斥项只勾当前值。启动、录音、恢复及收尾锁定会话设置，父项加「（当前会话不可切换）」。未移植的动作不提供占位按钮。

| 顺序 | macOS 原项 | Phase 1 桌面范围与偏差 |
| --- | --- | --- |
| 1 | 状态：待命 / 听写中… / 已停止听写，正在识别最后一段…，输入：…，会话诊断，上次：… | 状态与输入只读。保留私密正文仅在卡片查看的约束，不在托盘公开上次转写。诊断未全移植。托盘悬浮提示固定为 Voice2Text，未移植启动省略号、实时与混合徽标、设备选择中和恢复后缀、动态错误提示。 |
| 2 | 听写热键，录音指示：胶囊 + 圆点，连续监听开始/停止提示音 ✓ | 使用 Ctrl+Shift+R（末键可设，Portal 显示实际授权并跟踪重绑，注册失败提示改用托盘），提示当前热键。桌面补充开始听写 / 停止听写、取消，左键切换。仅胶囊，圆点、定位开关与提示音待移植。 |
| 3 | 本地 ASR：已停止，点击启动并切换 / 正在启动… / 模型加载中… / 运行中（当前使用） / 运行中，点击切换使用 / 正在停止… / 错误，点击重试，当前 ASR：…（点击切回上次） | 当前地址只读。服务进程管理、手动切回属后续工作。 |
| 4 | ASR 服务地址设置… | 打开「服务地址」。Wayland 另保留自动上屏授权。 |
| 5 | 去除语气词和口吃 ✓，默认使用 AI 润色 ✓（LLM 未配置时禁用），转写模式，切段方式，静音时长，停止监听后自动发送 ✓，结束后复制全文到剪贴板 ✓，编辑 AI 润色模板…，编辑 ASR 热词库… ✓，LLM 设置… | 清理、全文复制和热词偏置默认开。自动发送仅 Windows 支持，默认关。编辑热词的勾反映偏置。AI、LLM、实时与混合的完整交互留待 Phase 2，托盘不展示。保留已有 JSON 分段时序兼容。 |
| 6 | 转写历史记录 ⌘H，最近未插入的文字（N），开始会议录音 / 会议录音进行中（点击打开窗口） ⌘M，⏹ 停止会议录音…，会议记录 ⌘N | 仅 N > 0 时提供最近卡片。图形界面故障时禁用窗口项，改为明确标注的「复制最近未插入的文字（N）」操作。完整历史和会议待移植。 |
| 7 | 热键提示，停顿时自动转写 | 显示本平台键位，Esc 取消以注册成功为准。 |
| 8 | 退出 Voice2Text ⌘Q | 菜单退出，交互终端 q。 |

- [HotkeyManager.swift](../macos/Voice2Text/HotkeyManager.swift) 的「当前：…」下依次为长按左 ⌥ 说话（松开结束，默认）、长按 ⌥ 说话（松开结束）、按住右 ⌥ 说话（短按切换）、双击 ⌥ 原文，三击 ⌥ AI 润色（无 LLM 时双击 ⌥ 原文转写）、双击 ⌘、双击 ⌃、双击 ⇧、按下 ⌥⌘、恢复默认。八套全局手势尚未移植。
- 原「转写模式」为标准 / 实时 / 混合近实时（推荐）。[DictationSegmentation.swift](../macos/Voice2Text/DictationSegmentation.swift) 的「切段方式」为能量法 / Silero VAD（默认），「静音时长」为 0.6 / 0.8（默认）/ 1.2 秒，仅 Silero 可选，标准模式生效。能量法标准静音 1.8 秒。回退只影响当次会话，注记与原版一样保留到下次听写启动。
- [ASRSettingsWindow.swift](../macos/Voice2Text/ASRSettingsWindow.swift) 保存后留窗。桌面提供「本地（默认）」「远端 HTTPS 示例」和自定义地址，省略 MLX 名称与非回环 HTTP 示例，显示转写与健康检查接口预览。桌面额外保留模型、热键和听写参数，令牌仅由环境提供，不展示会议配置。[HotwordEditorWindow.swift](../macos/Voice2Text/HotwordEditorWindow.swift) 标题「ASR 热词库」，正文「编辑本地 ASR 热词库」，启用热词偏置（即时保存）、字数、恢复默认种子词表、保存关闭，草稿关闭确认。关闭编辑窗不退出托盘。
- [DictationCapsuleWindow.swift](../macos/Voice2Text/DictationCapsuleWindow.swift) 底部非激活胶囊显示准备、电平、时长、识别中…和终态。原指示选项为底部胶囊 + 光标圆点（默认）/ 仅底部胶囊 / 仅光标圆点，另有「在 VS Code、Slack 等应用中定位光标」「在 Chrome、Edge 等浏览器中定位光标」。[InsertFallbackCard.swift](../macos/Voice2Text/InsertFallbackCard.swift) 右下角卡片悬停暂停 20 秒倒计时，复制 / 全部复制、关闭，进程内最近 20 条。保留现有安全复核、Linux 全文合并及纯 Wayland 浮窗限制，详见 README。
