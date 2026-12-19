# Voice2Text 托盘与窗口核对表

依据 `22a241a` 的 [project.yml](../macos/project.yml)、[Info.plist](../macos/Voice2Text/Info.plist) 和 [Voice2TextApp.swift](../macos/Voice2Text/Voice2TextApp.swift) 中的 buildStatusMenu、updateIcon、menuBarIcon。产品名和普通提示均为 Voice2Text，LSUIElement 常驻。待命 mic，录音 mic.badge.plus 优先于处理中 ellipsis.message，恢复中 mic.badge.xmark。Windows 与 Linux 共用自绘对应图形。AI sparkles 和会议 record.circle 留待 Phase 2。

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

## 逐窗核对

核对基线为上面的 Swift 源码。Windows 和 Linux 共用 [settings.rs](app/src/gui/settings.rs)、[capsule.rs](app/src/gui/capsule.rs)、[card.rs](app/src/gui/card.rs) 和 [窗口事件处理](app/src/gui/mod.rs)。下表记录当前已有窗口的操作和差异，未把源码对照当作双端实机验收。

| 窗口与 Swift 证据 | 输入、默认值及结果 | 核对方式或平台差异 |
| --- | --- | --- |
| [热词菜单](../macos/Voice2Text/Voice2TextApp.swift#L564) 与 [editHotwords](../macos/Voice2Text/Voice2TextApp.swift#L1258) | 勾只显示偏置，配置锁定时禁用。点击只唤起编辑器，勾选或保存后刷新托盘。 | Windows 用 MF_CHECKED，Linux 用普通命令的 ✓ 前缀，避免宿主先切换。测试 `hotword_command_is_checked_only_from_saved_config`、`hotword_status_is_a_command_even_on_repeated_activation`。 |
| [服务地址](../macos/Voice2Text/ASRSettingsWindow.swift#L51) | 520 × 500，打开聚焦基础地址。快速选择依次为本地、远端 HTTPS 示例、局域网服务示例、自定义。编辑同步更新转写接口与健康检查，错误时显示横杠。留空保存恢复本地 19527。 | 本地标签省略 MLX，适用于 CPU 和独显。局域网示例使用 HTTPS，避免提供客户端禁止保存的非回环 HTTP。无会议转写、检查服务菜单时不提示使用这些功能。 |
| [识别地址与令牌](../macos/Voice2Text/ASRSettingsWindow.swift#L150) 及 [默认地址](../macos/Voice2Text/DiarizationService.swift#L85) | 识别地址默认为本地 19528，录音结束后自动识别说话人默认关。访问令牌以密码框编辑、去首尾空白，留空移除覆盖。 | 会议选项只保存，普通听写不调用说话人服务。无内置令牌，ASR_API_KEY 优先；其余由[系统凭据库](app/src/credentials.rs)按地址绑定。测试 `token_never_follows_endpoint_changes`。 |
| [服务地址保存与恢复默认](../macos/Voice2Text/ASRSettingsWindow.swift#L302) | 两地址都有效才提交。保存后留窗，恢复默认立即重置两地址、说话人开关及令牌。重新聚焦基础地址。 | `service_addresses_commit_together_and_reset_immediately`。听写参数收在下方折叠区。保留命令行覆盖、重启提示和 Wayland 授权按钮。 |
| [热词库](../macos/Voice2Text/HotwordEditorWindow.swift#L35) 和 [存储](../macos/Voice2Text/HotwordStore.swift#L28) | 500 × 460，标题「ASR 热词库」，正文「编辑本地 ASR 热词库」。默认启用热词偏置，开关立即单独保存。词条数与字数位于编辑区上方，超 8192 字变色，保存截取前 8192 字。空白、默认种子、自定义分别显示提示，保存关闭，清空后不再播种。 | [种子](core/src/hotwords.txt)与 HotwordSeed.swift 逐行相同。测试 `opening_and_toggling_keep_the_hotword_draft_separate`。再次点击已打开的窗口保留未保存草稿。 |
| [放弃修改](../macos/Voice2Text/HotwordEditorWindow.swift#L214) 与 [恢复种子](../macos/Voice2Text/HotwordEditorWindow.swift#L298) | 「放弃未保存的修改？」提供「继续编辑」或「放弃修改」。点「恢复默认种子词表」显示「恢复为内置种子词表？」及「取消」「恢复」，确认仅改草稿。 | 两个确认都禁用底层编辑区，Enter 和 Esc 取保守选项。使用窗内确认，系统剪切、复制、粘贴、全选使用 Ctrl 组合键。 |
| [预热和录音胶囊](../macos/Voice2Text/DictationCapsuleWindow.swift#L280) | 底部偏移 44，高 38。前 250 ms 空心点和三条平条，随后「准备麦克风…」，已注册 Esc 才追加「（Esc 可取消）」。九条电平 −55 到 −15 dBFS，上升 45 ms，回落 140 ms。时长、模式、公网标记，恢复中冻结电平并提示「录音中断，正在恢复」。 | `dwell_and_meter`、`overlay_focus_and_copy`。原生材质、光标圆点及定位选项未移植。纯 Wayland 无法定位浮层时使用托盘提示。 |
| [临时提示与终态](../macos/Voice2Text/DictationCapsuleWindow.swift#L95) | 「已转写 N 字」1.5 秒，「这段未插入，见右下角」2 秒，收尾「识别中…」。已插入、部分未插入、没识别到内容、转写失败、已取消分别停留 2、2.5、1.5、3、1.2 秒。按实际结果附加发送、全文已复制或取消保留字数。 | [live.rs](app/src/live.rs) 在无法确认投递或残稿时优先警示，避免误报成功。未接入 AI 润色状态。 |
| [回退卡片与计时](../macos/Voice2Text/InsertFallbackCard.swift#L22) | 单段安全输入提示，多段显示「N 段没有插入」和最近一段原因。有可能已输入的内容时改为「N 段听写待核对」，逐行提示前缀风险及残稿。20 秒倒计时，悬停暂停，新内容重置。关闭只清当前批，最近最多 20 条，菜单重开。 | 目标变化时用「当前窗口」而不采集应用名称。保留权限、残稿和可能部分输入警示。Linux 按会话提供全文卡片。重开历史不会缩短超过 20 条的可见批。 |
| [卡片按钮](../macos/Voice2Text/InsertFallbackCard.swift#L578) | 「复制」或「全部复制」按顺序无分隔拼接，成功显示「已复制」并在 1.6 秒后关闭，失败显示「复制失败，请重试」。逐行复制显示「已复制」或「失败」，单独复位，卡片不关闭。新内容撤销旧反馈。 | `new_private_text_does_not_inherit_copy_feedback` 与 [Cards 测试](core/src/insertion.rs)。 |
| Linux 听写控制窗口 | 没有托盘和终端时提供开始或停止、取消、最近未插入的文字、服务地址、热词库和退出。 | macOS 无对应窗口，保留可用的控制和交付入口。 |

本地验证覆盖 Linux Xvfb 窗口、GTK 密码框和延迟粘贴、虚拟 KWin 原生与 XWayland 剪贴板、隔离 D-Bus Portal 按键。Windows x64 / ARM64 只做严格 Clippy，原生窗口、凭据库交互和实际桌面应用投递仍需实机验收。
