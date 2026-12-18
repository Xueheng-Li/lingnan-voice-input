# Phase 1 RFC · Linux / Windows 桌面听写与本地 ASR

**状态**　Gate 1 待独立审校。本次提交包含服务端适配器、离线契约测试和 CI 配置。桌面模块、安装包与实机结果属于后续验收范围。

**目标**　将现有 Voice2Text 忠实迁移到 Linux 和 Windows 的 x86-64、ARM64。唯一产品行为基线为 `33c17c2` 的 [macOS 客户端](../apps/macos/Voice2Text/)。保留原功能、交互顺序、默认值、文案和状态反馈。平台适配只替换系统能力和键位显示。下文的 Swift 文件均相对此目录。可以先实现标准听写，再接入实时、混合、润色与会议。任一子集跑通只算里程碑，不能据此宣布迁移完成。未移植或受平台权限限制的项目须逐项登记并独立复核。

## 1. 边界与数据流

| 目录 | 职责 |
| --- | --- |
| `apps/desktop`（规划） | 纯 Rust 核心。主线程处理托盘、轻量浮窗与平台事件。音频线程和 HTTP 任务通过有界队列交换带有会话 ID 和段号的消息。无需内嵌浏览器或 Python |
| `apps/desktop/src/audio`、`vad` | `cpal` 设备采集、混单声道、流式重采样、`ort` ONNX Runtime、分段状态机和 WAV 编码 |
| `apps/desktop/src/asr`、`session` | 请求构造、超时和取消、按段号合并结果、按会话丢弃迟到回包、全文保留 |
| `apps/desktop/src/platform/{linux,windows}`、`ui` | 热键绑定、目标识别、落字与剪贴板、托盘和回退卡片。核心仅依赖 Rust trait |
| `services/local-asr/server.py` | FastAPI 生命周期、限流、音频预算、临时文件、ffmpeg、任务队列与持久化 |
| `services/local-asr/backends` | 内置 Provider 白名单、可选运行时延迟导入、模型加载、推理与结果标准化。HTTP 输入不能指定 Python 模块、设备或权重路径 |
| `apps/macos`、`apps/ios`、`shared/vad` | 保持只读。macOS 定义产品行为，shared/vad 提供模型数值参照。Swift / CoreML 不链接进 Rust 客户端 |

### 1.1 托盘对照清单

按 [Voice2TextApp.swift](../apps/macos/Voice2Text/Voice2TextApp.swift) 的 `buildStatusMenu` 自上而下验收。Gate 3 用相同的配置与事件驱动菜单模型，Gate 4、5 在各系统检查实际点击、勾选、禁用、提示和子窗。以下是迁移要求，当前桌面实现均待验收。

| 顺序 | 项目、初始值与事件 |
| --- | --- |
| 1 状态 | 只读「状态：…」，有值时依次显示输入设备、会话诊断（自愈、弱音丢弃等）和「上次：…」 |
| 2 触发 | 「听写热键」当前值、八个互斥预设及「恢复默认」。「录音指示」三选一及光标定位开关。「连续监听开始/停止提示音」默认关，不可用时禁用 |
| 3 端点 | 「本地 ASR」依状态显示「已停止，点击启动并切换」「正在启动…」「模型加载中…」（启动、加载可点击取消）、「运行中（当前使用）」（点击停止）、「运行中，点击切换使用」「正在停止…」（禁用）或「错误，点击重试」。「当前 ASR」有上次端点时可切回，随后是「ASR 服务地址设置…」 |
| 4 听写 | 「去除语气词和口吃」默认开，「默认使用 AI 润色」默认关，LLM 未配置时标明并禁用。「转写模式」按标准（默认）、实时、混合近实时（推荐）排列，仅在选中项下显示模式说明。「切段方式」能量法 / Silero VAD（默认），Silero 标准模式的「静音时长」0.6 / 0.8（默认）/ 1.2 秒 |
| 5 收尾与设置 | 「停止监听后自动发送」默认关，「结束后复制全文到剪贴板」默认开。「编辑 AI 润色模板…」需已配置 LLM，「编辑 ASR 热词库…」勾选反映是否启用（默认开），「LLM 设置…」 |
| 6 记录 | 「转写历史记录」⌘H。有未插入段时才出现「最近未插入的文字（N）」。「开始会议录音」⌘M，录制中改为「会议录音进行中（点击打开窗口）」并增加「⏹ 停止会议录音…」，随后是「会议记录」⌘N |
| 7 尾部 | 当前热键用法、按需显示的第二行提示（只读），「退出 Voice2Text」⌘Q。Linux / Windows 将上述菜单快捷键的 ⌘ 映射为应用内 Ctrl，不抢占其他应用快捷键 |

启动时快照会话配置。启动、监听、恢复、停止、处理和等待重启等锁定期间，遵循 `isSessionConfigurationLocked`，模式等父项标明「当前会话不可切换」，子项禁用并显示原因，直至收尾完成。录音指示下两项定位选项例外，Electron（VS Code、Slack 等）默认开，Chromium 浏览器默认关，会话内可改，下次切换应用生效。

### 1.2 热键与会话轨迹

按 [HotkeyManager.swift](../apps/macos/Voice2Text/HotkeyManager.swift) 与 [HoldToTalkRecognizer.swift](../apps/macos/Voice2Text/HoldToTalkRecognizer.swift) 回放以下事件。每次起录绑定会话 ID，不能让旧松键停止新会话。落字目标另按段绑定。

- 默认「长按左 ⌥ 说话（松开结束）」，另可选任一侧 ⌥。单键按住 0.35 秒开始，提前松开或在等待期间组成快捷键不启动。
- 「按住右 ⌥ 说话（短按切换）」按下即开始，按满 0.35 秒后释放结束，短按释放进入锁定，再次干净按放停止。阈值内组成快捷键则静默撤销。核对 0.4 秒冷却期和锁定图标。
- 「双击 ⌥ 原文，三击 ⌥ AI 润色」预设在未配置 LLM 时仅显示「双击 ⌥ 原文转写」。手势识别仍接受无其他按键干扰的三击，显式请求本次标准模式润色。监听中单击停止。其余四项为双击 ⌘、双击 ⌃、双击 ⇧、按下 ⌥⌘。双击窗口 0.35 秒。
- 启动、监听和收尾提交前按 Esc 取消，应用菜单打开时先由菜单处理。停止采集，撤销在途请求，屏蔽迟到结果，保留已输入的字，不发送、不写会话剪贴板。组合键撤销不显示取消终态。
- 两平台以左右 Alt 对应 ⌥、系统键对应 ⌘。只有可区分左右、按放和组合键的路径才启用相应预设。保护 AltGr、输入法和系统保留键。缺失能力时标明受限，提供重绑切换组合键或托盘入口，不能伪造释放事件。见第 4 节。

### 1.3 录音指示与状态胶囊

以 [DictationCapsuleWindow.swift](../apps/macos/Voice2Text/DictationCapsuleWindow.swift) 的状态选择与计时为准。「底部胶囊 + 光标圆点（默认）」「仅底部胶囊」「仅光标圆点」保留原选择及说明。找不到光标时双指示隐藏圆点，仅圆点则停靠底部。会议或关闭胶囊时不出现听写胶囊。浮层不抢焦点，不重复弹出同义提示。以逻辑点对照原版高度 38、圆角 19、底部间距 44，九根音量条覆盖 −55 到 −15 dBFS，上升 45 ms、回落 140 ms。

| 状态 | 可见内容与优先级 |
| --- | --- |
| 启动 | 紧凑预热，超过 0.25 秒显示「准备麦克风…（Esc 可取消）」 |
| 监听 | 常态显示时长 m:ss 或 h:mm:ss，原文 / AI / 实时 / 混合小标，按需显示锁和「公网」。恢复或临时插槽替换时间与小标。依次优先「录音中断，正在恢复」、临时插槽「已转写 N 字」1.5 秒或「这段未插入，见右下角」2 秒、非混合在途润色或识别扫光、混合草稿蓝色电平、普通监听 |
| 收尾 | 「识别中…」或「润色中…」，仅识别时显示备用端点的「公网」。取消后不闪回处理中 |
| 终态（按优先级） | 「已取消」有保留时加「 · 已输入的 N 字保留」1.2 秒 →「已插入 N 字 · K 段见右下角」2.5 秒 →「已插入 N 字」按实际追加「并发送」2 秒 →「转写失败，没有插入内容」3 秒 →「没识别到内容」1.5 秒。部分和成功仅在实际复制后追加「 · 全文已复制」 |

以 [UISnapshotRenderer.swift](../apps/macos/Voice2Text/UISnapshotRenderer.swift) 在 Mac 上执行 `Voice2Text --render-ui-snapshots <dir>` 生成基准。按同一状态、文字、音量与主题逐张配对，每主题 16 个胶囊、4 个卡片（单条、两条、安全输入、长文滚动）、3 个增强对比度样例，浅暗合计 46 张。统一缩放后叠图检查布局、内容、层级和截断，字体、材质与系统定位差异逐项说明。另录屏比对转场、驻留、减少动态效果、焦点和读屏反馈，静态截图不能替代事件轨迹。

## 2. 音频与 VAD 契约

1. `cpal` 回调只拷贝样本入队。队列溢出要提示录音不完整，禁止阻塞采集。单一消费者将样本归一化到 [-1,1]，有状态地转成 16 kHz mono Float32。采样率变化时排空旧重采样器后重建。
2. 发行时从 `silero-vad==6.2.3` 固定 `silero_vad.onnx`，记录下载来源和完整 SHA-256，随包带上 [MIT 声明](../shared/vad/LICENSE-silero-vad.txt)。不在首次录音时联网下载。以 [现有转换脚本](../shared/vad/Tools/convert_silero_coreml.py) 的 ONNX 参照实现为准。每流独立保存 64 个历史样本及形状 [2,1,128] 的 Float32 状态。每步输入 `input` 为 [1,576]（64+512），`state` 和标量 int64 `sr=16000`，成功后更新概率、状态和历史。新会话全部清零。
3. 听写切段以 [DictationSegmentation.swift](../apps/macos/Voice2Text/DictationSegmentation.swift) 的 `SileroActivityTracker`、`SileroSegmentationPolicy` 和 [AudioRecorder.swift](../apps/macos/Voice2Text/AudioRecorder.swift) 的实际送段路径为准。每 512 样本 32 ms，首窗取原值，随后为 0.35 × 前值 + 0.65 × 当前值。达到 0.5 进入，连续语音至少 0.25 秒确认，确认后大于 0.35 保持。段间保留概率平滑。尚无确认语音、无活跃语音串且尾静音达到 0.5 秒时可裁前缀，保留至少 0.5 秒尾音及未处理样本。累计响声达到 0.4 秒时保护疑似轻声，缓冲达 12 秒再允许裁剪。
4. 按下表判定。`shared/vad` 通用分段器的 15 秒软切和 20 秒硬切均不应用于 macOS 听写。Silero 加载或推理失败、积压超过 2 秒、处理满 3 秒音频后耗时占比超过 0.5 时，本次会话改用能量法，保留缓冲且不重复提交，提示「本次已回退能量法」，下次重新尝试。能量法沿用 `SpeechActivityDetector` 与 `NoiseFloorEstimator`，RMS 平滑系数 0.4，动态静音阈值 `clamp(噪声底 × 1.8, 0.006, 0.045)`，起音阈值 `max(静音阈值 × 1.6, 0.012)`。
5. 小端 RIFF/WAV 16 kHz mono PCM16。自动提交要求原始 PCM 字节数标准 >1000，实时和混合 >9600。已确认 Silero 段 RMS >0.002，能量法 >0.005。手动停止单独判定尾段，各模式均须 >1000 字节且 RMS >0.002。弱音丢弃计入诊断，避免静音幻觉。不得套用通用分段器的 flush 丢尾逻辑。

| 模式 | 触发与文本处理 |
| --- | --- |
| 标准 | Silero 确认后按所选尾静音 0.6 / 0.8 / 1.2 秒整段送出。连续说话超过 20 秒也不按时长强切。能量法用至少 0.5 秒语音和 1.8 秒静音 |
| 实时 | 尾静音 0.6 秒或累计语音 3 秒即提交，已落字不回改 |
| 混合近实时 | B 层优先，尾静音 1.5 秒或累计语音 9 秒即定稿。否则语音确认后 A 层至少间隔 1.2 秒，在有新音频且无冲突请求时刷新临时文字。能量法保留实时和混合的时序 |

### 2.1 文字管线与端点

- `HotwordStore` 首次填入种子，用户清空后不回填。限 8192 字符，按换行、中英文逗号、分号和顿号拆分，保留词内空格，忽略大小写稳定去重，以换行连接。禁用或空时不注入，支持扩展的 ASR 同送 `context`、`prompt`。
- 听写遵循 ASR → [DisfluencyFilter.swift](../apps/macos/Voice2Text/DisfluencyFilter.swift) 本地口语清理 → 可选 AI 润色 → 插入。保护至少两字的命中热词（如「璐璐」）。测「嗯」「呃」与「呃逆」、独立「额」、标点换行修复、「设设计」→「设计」，保留「谢谢」「清清楚楚」「今天天气」「3班班主任」。清理幂等，清空不落字，会议不套用。实时、混合禁用自动润色。三击显式请求优先于实时、混合设置。仅本次转为标准模式，若润色不可用则以标准模式输出原文并提示「AI 润色不可用，本次改用原文转写」。流式润色中断时复核已输入前缀，避免丢字或重复粘贴。
- `ProvisionalTextController` 仅按字素公共前缀修订本次尚未定稿的尾部。按会话、段号和修订轮次丢弃迟到、重复或过期结果，禁止覆盖用户编辑及已定稿文字。无法可靠验证编辑范围（如部分 Electron 编辑器）时仅提交定稿。缺段明确提示。

#### 端点看门狗

以 [Voice2TextApp.swift](../apps/macos/Voice2Text/Voice2TextApp.swift#L4400-L4434) 和 [EndpointFailover.swift](../apps/macos/Voice2Text/EndpointFailover.swift) 为准。仅允许切到用户已配置并授权的备用端点。看门狗每 4 秒检查一次，菜单展开时照常运行。检查热键和无声告警后，依次判断有声停滞、驱动重试队列、判断常规切换或切回。语音段一产出就更新活动时间，无需等待 ASR 应答。

1. **有语音但无成功**。正在录音、未处于音频恢复、该次停滞尚未告警，且 `now - lastSpeechSegmentAt <= 10 s`、`now - max(sessionStartedAt, recentSuccessAt) > 10 s` 时触发。即使失败计数为零，仍从主线路立即切换，调用 `pumpRetryQueue()` 处理可重试段。已在备用线路时也立即检查重试，不重复切换。只显示橙色「转写连不上，正在切换线路…」「录音没丢，正在自动重试」（6 秒，高优先级播报），抑制同一事件的蓝色提示。混合草稿不能清除告警。真实成功收起提示并允许下次独立停滞再次告警。近期无语音时交给无声检测。
2. **常规失败计数**。网络或 5xx 等可重试失败加一，鉴权、格式等永久错误既不累加也不清零，成功（含重试成功）清零。主线路累计达到三次可重试失败时切换。蓝色「已临时切到公网转写」「本地转写恢复后会自动切回」显示 4 秒，每会话最多一次。
3. **恢复**。切换时清零计数并并行尝试启动本地服务。临时使用公网时显示「公网」，保留手动切换的上次端点记录。看门狗在距上次探测至少 10 秒、无在途探测时检查本地主线路，仅对当前仍在录音的会话采纳结果。健康后静默切回、计数清零并刷新菜单。

### 2.2 落字、安全与剪贴板

1. 按 `InsertionSafety.swift` 在每段说完时绑定目标，落字前复核前台进程、焦点和安全输入。安全输入占用者为目标或未知时拦截，不能仅凭不同后台进程占用就认定前台为密码框。移植端无法可靠读取目标时保守转卡片，此处明确收紧原版不可读目标的兼容路径。部分写入提示可能已有前缀，禁止自动重发。
2. `TextInserter.swift` 的临时粘贴串行执行，保存原格式、写入、粘贴、约 300 ms 后检查变更计数及所有权。仅当仍是本次内容且目标已读取时恢复，用户中途复制则让位。无法保存或追踪时不用临时粘贴。
3. `InsertFallbackCard.swift` 在右下角显示不抢焦点的卡片，宽 340、边距 16，超过八行滚动。提示目标改变或安全输入等原因，可逐条或按原顺序无分隔复制全部。20 秒收起，悬停暂停，复制后 1.6 秒关闭，内容更新取消旧关闭动作。未插入段不进历史，最近 20 条可从菜单重开。安全输入仅允许用户显式复制。
4. `Voice2TextApp.swift` 的会话收尾独立于临时粘贴恢复。排空队列后，开启自动发送且确有插入、目标仍一致安全、未取消时至多发送一次。默认将实际插入与普通未插入段按顺序拼成全文，混合尾部去重，去首尾空白后写入剪贴板并保留。安全输入段永不自动复制。关闭全文复制、取消或结果为空不覆盖原剪贴板。核对混合安全段、焦点改变、用户抢写和取消后的最终剪贴板及终态文案。

### 2.3 会议与历史

Gate 4、5 分平台验证历史查看、会议窗口与记录列表，Gate 6 核对完整链路。按 `TranscriptionHistory.swift` 与 `HistoryWindow.swift` 保留最近 100 条转写，验证计数、复制、单条删除、清空及重启持久化。`RecordingMode.swift` 的「自动」默认尝试系统音频加麦克风，不可用时允许降为仅麦克风。「系统+麦」强制双路，不静默降级。「仅麦」不请求系统音频权限，「仅系统」不请求麦克风权限。按 `MeetingWindow`、`MeetingRecorder`、`MeetingStorage` 核对授权、录制、后台继续、从托盘重开、停止与中断恢复。按 `MeetingTranscriber`、`MeetingListWindow`、`MeetingDetailView`、`MeetingExporter` 和 `DiarizationService` 验收转写、记录详情、纪要、导出与可选说话人对齐。系统音频捕获和说话人运行时逐平台登记支持情况，缺失时标明不可用并列入未迁移清单。

## 3. 本地服务与远端接口

启动命令和依赖分层见 [服务说明](../services/local-asr/README.md)。每进程选择一个 Provider，优先级为 `server.py --backend`、`ASR_BACKEND`、`auto`。保留 `uvicorn server:app`、脚本与默认回环地址 `127.0.0.1:19527`。一份任务目录只运行一个服务进程，切换模型前先处理完已有任务，避免恢复时混用模型。

| 路由 | 默认模型与配置 | 热词与停止能力 |
| --- | --- | --- |
| Darwin arm64 → `mlx` | `MLX_ASR_MODEL`，默认 `mlx-community/Qwen3-ASR-1.7B-8bit` | `system_prompt`，沿用同线程 `stream_generate` 逐 token 检查。旧库缺少内部接口时保留启动告警和仅限长度的 `generate_transcription` 降级 |
| Linux / Windows 且 PyTorch 可见 NVIDIA CUDA 或 AMD ROCm → `transformers` | `TRANSFORMERS_ASR_MODEL`，默认 `Qwen/Qwen3-ASR-1.7B-hf`。两种 PyTorch 构建均通过 `torch.cuda.is_available()` 和 `cuda` 设备访问，具体可用性受驱动及平台限制 | [原生 Qwen3-ASR](https://huggingface.co/docs/transformers/model_doc/qwen3_asr) 的 `apply_transcription_request(prompt=...)`、`max_new_tokens` 和逐步停止条件。只解码新增 token，时间戳为整段粗粒度 |
| 其他环境 → `cpu` | `CPU_ASR_MODEL`，默认 faster-whisper 多语言 `tiny`、CPU int8。先实现这一条 CPU 路线，保留 ONNX ASR 适配器扩展点 | `initial_prompt`，15 s 窗共用剩余预算，跳过全零窗并保留后续时间偏移，非零轻声仍送入推理，每窗最多 216 个新 token，为提示和控制 token 留空间。CTranslate2 原生调用期间无法逐 token 中断，片段或窗口边界检查取消和期限，切窗可能影响跨窗词 |
| 客户端显式选择远端 | Base URL、模型名、可选 Bearer Token。用户在设置中确认目标后直接连接 | 仅默认依赖同步转写和 `text`。用 `prompt` 兼容普通服务，确认扩展能力后才发 `context` 或使用任务接口。远端限额和停止能力由服务决定 |

运行时按 [Backend 协议](../services/local-asr/backends/base.py) 调用 `load(repo)` 与 `infer(model, path, *, max_tokens, deadline_s, cancel, system_prompt)`。返回 `Transcript(text, segments, generation_tokens, stopped, language)`。共享单线程执行器和单槽信号量，模型加载、同步及任务推理固定在同一线程。torch 不可用时自动探测按 CPU 处理。已选后端缺依赖、权重或驱动时启动失败并提示，用户可显式改选。禁止出错后静默上传。Windows ARM64 等平台须独立核验推理库二进制可用性。

### HTTP 兼容清单

- `POST /v1/audio/transcriptions` 用 multipart 的 `file`、`model`、可选 `context` / `prompt`。保留同步热词表达式 `(context or prompt or "").strip() or None`，包括全空格 context 会遮住 prompt 的原有行为。模型字段兼容旧客户端，不能触发换模。新后端校验非空 PCM16 WAV 头，错误返回 400。默认同步上限为 16 MiB 和 300 秒，超过任一上限返回 413 并提示使用任务接口。MLX 保留原解码格式和时长估算。未加载 503，断连 499，推理失败 500，错误体含 `error`。
- 同步成功返回 `text`、`segments[{start,end,text}]`（秒）、`stopped`（`eos|max_tokens|deadline|cancelled`）、`generation_tokens`、`max_tokens`。保留 runaway_guard 默认预算 `min(8192, ceil(5 × 秒数) + 32)`，时长来自文件，期限为 max(10 秒, 音频时长)。排队时每 0.2 秒及拿到槽位后复查断连，解码中断连则发出取消信号并等待推理返回。协程取消时回收排队请求占用的槽位。推理已启动时，必须等专用线程结束本次调用才释放槽位并删除临时 WAV。
- `GET /v1/models` 返回 `object=list`、`data` 中的逻辑模型 ID 和归属。MLX 维持 `Qwen3-ASR-1.7B` / `local-mlx`。模型 ID 为兼容别名，不暴露自定义模型目录。`GET /health` 保留 `status, engine, busy, queued`，解码期间仍可响应。异步 worker 意外退出时健康检查返回 503 和 `status=degraded`，新任务入口拒收并返回 503。
- `POST /v1/jobs` 按原字段上传，热词分别去空白后优先 context。缺 ffmpeg 返回 503。建目录、写入音频或保存初始状态遇存储错误统一返回 JSON 503（`job storage unavailable`），仅清理本次已成功创建的目录。默认超过 2 GiB 返回 413。上传完成即返回 `job_id`、`queued` 及尚未知的空元数据。后台 ffmpeg 归一化后按默认 60 秒切块，每块以 16 token/s 加 32、上限 8192，期限 90 秒。逐块释放推理槽、累加时间偏移、原子写入 schema v1 的 `state.json`，重启时从已完成块之后继续。
- `GET /v1/jobs/{job_id}` 提供 `queued → processing → done/failed`、进度、部分段落和最终文本或错误。`DELETE` 清理任务，处理中写持久化取消标记，并向后端发出停止事件。worker 在推理返回后、提交检查点和终态前检查取消，即使是末块或推理抛错也优先清理。收到 DELETE 确认时原生调用可能仍在退出，清理完成后再查返回 404。处理中的 `was_processing=true` 只确认接收取消。先删音频和暂存文件，末尾再删状态、标记和目录。占用导致清理受阻时返回 503，`deleted=false`，解除占用后重试 DELETE。既有目录即使状态缺失、损坏或不可读也返回 503，仍可重试删除。有效 ID 仅目录不存在时返回 404。已结束任务默认保留七天。任务文件含原音频和热词，需使用用户私有目录。
- 任务遇到 `deadline` 或非 DELETE 的 `cancelled` 时报告 `failed`，错误标明块号及停止原因，进度、时间和段落只计入完整块。CPU 和 Transformers 触发 `max_tokens` 时同样失败。为兼容既有 MLX 限长行为，MLX 达到 token 上限仍交付已截断的段落，并用新增 `truncated_chunks` 列出从 0 开始的块号。失败任务不会在重启时自动重试。
- 保留客户端 `model` 字段，另存实际 `engine` 和配置模型标识的 SHA-256 摘要 `model_key`。恢复时任一不符则失败，要求重新提交。摘要不能检测同一路径下权重替换。旧任务缺少标识时告警、补记当前配置后继续，升级前应核对原模型。持久取消标记优先于恢复。
- 只有登记总帧数且 `decoded_atomic=true` 的检查点才可复用缓存，并需核对 WAV、PCM16、16 kHz 单声道及帧数。旧版、未登记、缓存缺失或不符时从原音频重新归一化，再验证总帧数。逐块必须读满 `min(块长, 剩余帧数)`，重建不符或短读时报失败。原子替换状态遇权限错误最多尝试三次。若连失败状态都无法写入，保留最后的完整检查点，此任务查询报 503，修复存储后重启恢复。其余任务继续运行。
- 新任务根及子目录按 0700 创建，POSIX 文件按 0600 创建，分块和归一化暂存文件在任务目录安全创建并先关闭再交给解码器，归一化成功后原子替换。Windows 用 [Python 受限目录 ACL](https://docs.python.org/3.13/library/os.html#os.mkdir)，验证只向所有者、管理员和系统账户授权。旧目录权限由管理员核查，服务不递归重设。

## 4. 桌面集成与发行

### 输入设备与恢复

按 `RecordingCuePlayer.swift` 的 `PreferredInputDeviceResolver` 优先恢复已保存设备 UID，再匹配规范化名称 External USB Mic（同名优先系统默认），最后用系统默认并告知用户。授权拒绝不得借回退绕过。

按 `Voice2TextApp.swift` 的设备切换与自愈路径保留逻辑会话。切换或看门狗重启时显示恢复态，分离旧流，等待新流回调确认后再继续切段。流 ID 隔离迟到数据，重建重采样器、模型流状态、未满窗和概率平滑，保留原采样率标记的有效音频与已确认的段内统计。同一切换至多一次「已切换到 X」或「已切换输入设备」并提示「录音继续」，同设备恢复提示「录音已恢复」。测试恢复中用户停止、旧流回调及无重复插入。权限撤销、确有音频缺口或恢复失败时提示不完整，终止采集并隔离旧回包，不自动提交残稿。

### Linux（Debian / Ubuntu 与 Fedora 系）

- GNOME 和 KDE Plasma Wayland 均优先探测 [GlobalShortcuts Portal](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.GlobalShortcuts.html)。建立会话、请求绑定，处理 Activated / Deactivated、授权拒绝、会话失效和冲突。缺少可靠释放事件时改用切换模式。接口缺失或拒绝时保留托盘按钮和桌面环境自定义快捷键入口。X11 原生会话可用 XGrabKey 并核对 KeyPress / KeyRelease，XWayland 不能视作全局 X11。
- IBus / Fcitx5 继续由用户管理，避开输入法切换组合键，尊重预编辑和候选态，不修改系统输入法设置。无法确认焦点、密码框、预编辑状态或粘贴授权时使用回退卡片。Portal 热键授权不授予键盘注入能力。Wayland 无安全写入通道时提示用户手动粘贴。X11 可在目标复核后模拟粘贴。
- 自动粘贴只在能保存原格式及跟踪所有权时进行。等待目标读取后，仅当剪贴板仍为本次内容才恢复快照，其他应用已写入则放弃恢复。失败或格式不可保存时转回退卡片，独立遵循第 2.2 节的会话末复制规则。不得反复发送可能已成功的文本。
- Ubuntu / Debian 构建基础包用 `apt install build-essential pkg-config libasound2-dev libsndfile1 ffmpeg`。Fedora 用 `dnf install gcc pkgconf-pkg-config alsa-lib-devel libsndfile ffmpeg-free`，按目标格式实测 [ffmpeg-free](https://packages.fedoraproject.org/pkgs/ffmpeg/ffmpeg-free/) 解码能力。ffmpeg 仅服务端任务需要。桌面另备 Rust stable、`xdg-desktop-portal` 和对应的 `xdg-desktop-portal-gnome` 或 `xdg-desktop-portal-kde`，核查 PipeWire / ALSA 路径。托盘不可见时仍可从应用启动器打开控制窗。
- Fedora 以 SELinux Enforcing 为验收基线。普通用户进程按 XDG 目录存储配置、模型缓存和状态，运行时走用户会话 D-Bus。遇拒绝记录 AVC 原因并修正安装路径、标签或权限，不关闭 SELinux，不要求 root 常驻或直接读取输入设备。
- 每架构产出同版本 `.deb` 与 `.rpm`，附桌面入口、模型校验和、ONNX Runtime 与第三方许可证。安装包不捆绑大 ASR 权重或 GPU 驱动。验证升级、卸载、保留用户配置和回滚。Fedora 衍生版按相同依赖与桌面能力逐项确认。

### Windows

**音频输入**　`cpal` 采用 [WASAPI](https://learn.microsoft.com/en-us/windows/win32/coreaudio/wasapi) 共享模式录麦克风，与其他录音应用共用端点。按上述设备规则打开输入端点，仅在跟随默认时响应默认端点切换。协商端点支持的采样率、声道布局与样本格式，将交错的 Float32 或整数样本按格式归一化、按声道布局混为单声道，再经有状态重采样输出 16 kHz。未知布局或格式应明确报错。麦克风访问被拒时结束会话并引导用户检查 Windows 麦克风隐私设置，禁止自动改用其他设备录制。

默认输入切换、拔出设备或[端点失效](https://learn.microsoft.com/en-us/windows/win32/coreaudio/recovering-from-an-invalid-device-error)时，控制线程重新枚举端点、协商格式并重建 WASAPI 流。按上述恢复流程区分成功续录与不可恢复的缓冲断裂（如时间戳断裂或队列溢出），后者等用户重新发起录音。

**热键与落字**　使用 RegisterHotKey 注册可配置组合键，冲突时提示重绑并允许托盘触发。RegisterHotKey 只支持此处的切换入口。长按、锁定及多击需另有系统许可的按下和释放事件源，缺失时按第 1.2 节标明限制。写入前复核前台 HWND、焦点、安全输入与进程令牌完整性级别。目标提权且高于本进程、无法查询或焦点改变时禁止自动写入。普通目标使用 [SendInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput) 的 Unicode 事件，检查已发送事件数。返回值和 GetLastError 无法单独识别 UIPI，部分写入须告知用户并显示全文，不重发、不要求客户端提权。分别验证 x64 / ARM64 安装包、运行库和卸载。

本地服务默认只监听回环，局域网部署由用户自行配置认证与网络隔离。远端默认 HTTPS，令牌保存在系统密钥存储，日志不记录令牌、识别文本、音频或热词。取消后删除客户端临时音频。

## 5. CI 与六道 Review & QA Gates

[工作流](../.github/workflows/cross-platform-ci.yml) 在推送、PR 与手动触发时运行。使用 [四个原生 Runner](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) `ubuntu-latest`、`ubuntu-24.04-arm`、`windows-latest`、`windows-11-arm`。uv 在服务目录创建 Python 3.13 的 `.venv`，安装测试依赖后离线执行 `pytest tests -q -m "not slow"`。模型运行时和已归一化 WAV 的 ffmpeg 解码由夹具替代，HTTP、队列、时长读取与分块逻辑真实运行。另在 Ubuntu 上用 `fedora:latest` 验证 dnf 安装、ALSA pkg-config 与同一离线套件。下载工具、镜像和依赖需要联网，测试不需要下载权重。

当前尚无 Rust 工程，选用 checkout 后的 `hashFiles('apps/desktop/Cargo.toml')` 检测，避免空工程制造构建通过的假象。首次桌面提交须包含 `Cargo.lock`，随后在四个平台执行 `cargo build`、`cargo test` 和 `cargo clippy --all-targets -- -D warnings`，均带 `--workspace --locked`。开始桌面交付后移除条件，防止清单误删导致跳过。容器测试不能验证真实桌面授权、SELinux、驱动或推理质量。

Gate 4 和 5 每个平台均需提交第 1、2 节对照清单，每行记录 Swift 来源、前置配置、输入事件、预期与实测状态轨迹、截图及偏差原因。核对 46 张快照和托盘菜单，实测八个热键预设的可用性与受限提示、设备恢复、三种模式、口语清理与热词、AI、端点切换、历史、四种会议模式、落字和卡片。验证临时粘贴恢复及中途抢写。另验收会话末全文复制默认开启、显式关闭、取消、空内容、安全输入及普通未插入段。安全输入自动泄露或写入错误目标均阻断。

Gate 3 用可控时钟回放下列轨迹，Gate 4、5 在各平台用模拟端点重放并核对请求、提示和菜单。对照 [ReliabilityFailoverTests.swift](../apps/macos/Voice2TextTests/ReliabilityFailoverTests.swift#L193-L257)，切换测试预设已授权备用端点。

| 输入轨迹 | 必须观察到的结果 |
| --- | --- |
| 0 秒启动，11 秒产出语音段，12 秒轮询，无成功、失败计数 0 | 立即切换、检查重试队列，仅一条橙色提示。16 秒持续停滞不重复告警，混合草稿不收起提示 |
| 分别改为近期无语音、8 秒已有成功、距上次成功恰好 10 秒、恢复中或已停止 | 均不触发停滞切换。另测语音恰在 10 秒前且无成功超过 10 秒，仍满足时间条件 |
| 真实成功后再次出现独立停滞，仍在备用线路 | 可再次橙色告警并立即检查重试，不重复换线。主端点探测失败保持备用，恢复健康后静默切回 |
| 无停滞时依次收到网络错误、鉴权错误、两次 5xx | 计数 1、1、2、3，常规切换并清零，蓝色提示每会话至多一次。另测中途成功清零、未授权时零外发 |
| 未配置 LLM，当前设置为混合，干净三击 ⌥ | 菜单只提示双击，三击仍请求 AI，本次标准模式原文并提示降级，下次普通启动仍为混合 |

每道门由独立审校者对提交、测试记录与失败复现步骤复核。阻断问题修复后重跑，未验证的平台不得标记通过。

| Gate | 审查与通过条件 |
| --- | --- |
| 1 架构与兼容基线 | 对照上述 Swift 源码逐项复核菜单、文案、默认值、按放与设备轨迹、胶囊、分段、清理、剪贴板、两条端点切换路径与恢复、历史及会议，核对目录白名单和 HTTP 字段。Apple 三目录差异为零，原离线断言全过，工作流静态检查通过 |
| 2 ASR 与 CI | 四架构和 Fedora 共五项 CI 全绿。Apple Silicon 在真实模型与三份合成音频上跑 `RUN_SLOW=1 ASR_TEST_FIXTURES=... pytest -m slow`，确认文本和 token 数一致。CUDA、ROCm 和 CPU 各做真实短句、热词、长任务、断连、无依赖和恢复测试，记录驱动、模型、延迟与停止粒度 |
| 3 Rust 核心与行为对照 | 四架构构建、测试和 Clippy 通过。用同一组静音、合成语音和噪声回放逐窗比对 ONNX 参考，最大概率差 ≤1e-5。另以相同概率序列和时间戳对照 macOS 听写策略，段号和切点一致。验证三档静音、超过 20 秒连续语音不硬切、实时与混合阈值、短尾词、换采样率和 Silero 失败转能量法。逐项比对菜单与会话事件、热键、清理样例、胶囊状态和卡片计数 |
| 4 Linux 桌面 | Debian / Ubuntu 与 Fedora 分别覆盖 GNOME、KDE Wayland 及可用的 X11 会话，实测绑定拒绝、IBus / Fcitx5 预编辑、焦点切换、剪贴板竞争和卡片恢复。Fedora Enforcing 下无未解决的 AVC 拒绝，危险场景零误插 |
| 5 Windows 桌面 | x64 和 ARM64 实机验证 WASAPI 共享采集、拒绝麦克风权限、44.1/48 kHz 与单/双声道到 16 kHz mono 的转换、切换默认端点、设备失效重建、缓冲断裂与旧回包丢弃。复核热键冲突、中文与非 BMP 字符、普通和提权目标、密码框、部分写入和设备拔除。无自动提权、误插或重复提交 |
| 6 发布与回归 | 全矩阵复跑，逐项清点 Gate 1 映射的未迁移功能及平台限制，缺少证据或仍有未交付项不得宣称完整迁移。分别验证本地与远端听写、断网取消、隐私日志、包校验和、许可证、升级卸载与回滚。记录冷启动、峰值内存和端到端延迟，公开未支持组合，独立审校无阻断项后才申请发布 |
