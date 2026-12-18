# Phase 1 RFC · Linux / Windows 桌面听写与本地 ASR

**状态**　Gate 1 待独立审校。本次提交包含服务端适配器、离线契约测试和 CI 配置。桌面模块、安装包与实机结果属于后续验收范围。

**目标**　Linux 和 Windows 的 x86-64、ARM64 用户能从托盘或热键发起一次听写，查看录音状态，停止后在原输入位置得到定稿。无法可靠落字时保留可复制的全文。客户端可单独安装并直连用户选择的服务。首版聚焦标准听写，实时改写、双流会议采集、说话人识别和 LLM 润色不进入桌面关键路径。

## 1. 边界与数据流

| 目录 | 职责 |
| --- | --- |
| `apps/desktop`（规划） | 纯 Rust 核心。主线程处理托盘、轻量浮窗与平台事件。音频线程和 HTTP 任务通过有界队列交换带有会话 ID 和段号的消息。无需内嵌浏览器或 Python |
| `apps/desktop/src/audio`、`vad` | `cpal` 设备采集、混单声道、流式重采样、`ort` ONNX Runtime、分段状态机和 WAV 编码 |
| `apps/desktop/src/asr`、`session` | 请求构造、超时和取消、按段号合并结果、按会话丢弃迟到回包、全文保留 |
| `apps/desktop/src/platform/{linux,windows}`、`ui` | 热键绑定、目标识别、落字与剪贴板、托盘和回退卡片。核心仅依赖 Rust trait |
| `services/local-asr/server.py` | FastAPI 生命周期、限流、音频预算、临时文件、ffmpeg、任务队列与持久化 |
| `services/local-asr/backends` | 内置 Provider 白名单、可选运行时延迟导入、模型加载、推理与结果标准化。HTTP 输入不能指定 Python 模块、设备或权重路径 |
| `apps/macos`、`apps/ios`、`shared/vad` | 保持只读。现有 Swift / CoreML 管线提供行为参考，不链接进 Rust 客户端 |

会话依次进入空闲、录音、收尾、等待转写、落字或回退。热键按下时记录目标窗口与焦点身份，松开或再次触发时收尾。Esc、设备丢失和授权撤销均停止采集，取消在途请求并使会话 ID 失效。回包按段号去重排序，缺段明确提示，不能将残稿当作完整结果自动插入。浮窗显示麦克风状态、音量和错误，不抢占输入焦点。

## 2. 音频与 VAD 契约

1. `cpal` 回调只拷贝样本入队。队列溢出要提示录音不完整，禁止阻塞采集。单一消费者将样本归一化到 [-1,1]，有状态地转成 16 kHz mono Float32。采样率变化时排空旧重采样器后重建。
2. 发行时从 `silero-vad==6.2.3` 固定 `silero_vad.onnx`，记录下载来源和完整 SHA-256，随包带上 [MIT 声明](../shared/vad/LICENSE-silero-vad.txt)。不在首次录音时联网下载。以 [现有转换脚本](../shared/vad/Tools/convert_silero_coreml.py) 的 ONNX 参照实现为准。每流独立保存 64 个历史样本及形状 [2,1,128] 的 Float32 状态。每步输入 `input` 为 [1,576]（64+512），`state` 和标量 int64 `sr=16000`，成功后更新概率、状态和历史。新会话全部清零。
3. 对齐 [VADSegmenter](../shared/vad/Sources/VADSegmenter.swift) 的 32 ms 窗，首窗直接取概率，此后按 0.35 × 前值 + 0.65 × 当前值平滑。进入阈值 ≥0.5，保持阈值 >0.35，确认语音 0.25 s，静音结束 0.8 s，前垫最多 0.5 s 且不重复上一段语音。段长满 15 s 后遇 0.2 s 静音软切，满 20 s 在窗边界硬切并无缝续接。
4. 停止时排空重采样器，处理完整窗，丢弃不足 512 样本的余量，保留未确认的短尾词。跟踪段外疑似语音，模型加载或推理失败时可用本次录音缓冲回退到定长切片并提示用户，避免对同一语音重复落字。Int16 按截断到 [-1,1] 后乘 32767 转换，输出小端 RIFF/WAV PCM16 单声道 16 kHz。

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
- `GET /v1/models` 返回 `object=list`、`data` 中的逻辑模型 ID 和归属。MLX 维持 `Qwen3-ASR-1.7B` / `local-mlx`。模型 ID 为兼容别名，不暴露自定义模型目录。`GET /health` 保留 `status, engine, busy, queued`，解码期间仍可响应。
- `POST /v1/jobs` 按原字段上传，热词分别去空白后优先 context。缺 ffmpeg 返回 503，默认超过 2 GiB 返回 413。上传完成即返回 `job_id`、`queued` 及尚未知的空元数据。后台 ffmpeg 归一化后按默认 60 秒切块，每块以 16 token/s 加 32、上限 8192，期限 90 秒。逐块释放推理槽、累加时间偏移、原子写入 schema v1 的 `state.json`，重启时从已完成块之后继续。
- `GET /v1/jobs/{job_id}` 提供 `queued → processing → done/failed`、进度、部分段落和最终文本或错误。`DELETE` 清理任务，处理中写持久化取消标记，并向后端发出停止事件。worker 在推理返回后、提交检查点和终态前检查取消，即使是末块或推理抛错也优先清理。收到 DELETE 确认时原生调用可能仍在退出，清理完成后再查返回 404。未知任务 404，已结束任务默认保留七天。任务文件含原音频和热词，需使用用户私有目录。
- 任务遇到 `deadline` 或非 DELETE 的 `cancelled` 时报告 `failed`，错误标明块号及停止原因，进度、时间和段落只计入完整块。CPU 和 Transformers 触发 `max_tokens` 时同样失败。为兼容既有 MLX 限长行为，MLX 达到 token 上限仍交付已截断的段落，并用新增 `truncated_chunks` 列出从 0 开始的块号。失败任务不会在重启时自动重试。
- 保留客户端 `model` 字段，另存实际 `engine` 和配置模型标识的 SHA-256 摘要 `model_key`。恢复时任一不符则失败，要求重新提交。摘要不能检测同一路径下权重替换。旧任务缺少标识时告警、补记当前配置后继续，升级前应核对原模型。持久取消标记优先于恢复。
- 新任务根及子目录按 0700 创建，POSIX 文件按 0600 创建，分块和归一化暂存文件在任务目录安全创建并先关闭再交给解码器，归一化成功后原子替换。Windows 用 [Python 受限目录 ACL](https://docs.python.org/3.13/library/os.html#os.mkdir)，验证只向所有者、管理员和系统账户授权。旧目录权限由管理员核查，服务不递归重设。

## 4. 桌面集成与发行

### Linux（Debian / Ubuntu 与 Fedora 系）

- GNOME 和 KDE Plasma Wayland 均优先探测 [GlobalShortcuts Portal](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.GlobalShortcuts.html)。建立会话、请求绑定，处理 Activated / Deactivated、授权拒绝、会话失效和冲突。缺少可靠释放事件时改用切换模式。接口缺失或拒绝时保留托盘按钮和桌面环境自定义快捷键入口。X11 原生会话可用 XGrabKey，XWayland 不能视作全局 X11。
- IBus / Fcitx5 继续由用户管理，避开输入法切换组合键，尊重预编辑和候选态，不修改系统输入法设置。无法确认焦点、密码框、预编辑状态或粘贴授权时使用回退卡片。Portal 热键授权不授予键盘注入能力。Wayland 无安全写入通道时提示用户手动粘贴。X11 可在目标复核后模拟粘贴。
- 自动粘贴只在能保存原格式及跟踪所有权时进行。等待目标读取后，仅当剪贴板仍为本次内容才恢复快照，其他应用已写入则放弃恢复。失败或格式不可保存时仅展示全文和显式复制按钮。不得反复发送可能已成功的文本。
- Ubuntu / Debian 构建基础包用 `apt install build-essential pkg-config libasound2-dev libsndfile1 ffmpeg`。Fedora 用 `dnf install gcc pkgconf-pkg-config alsa-lib-devel libsndfile ffmpeg-free`，按目标格式实测 [ffmpeg-free](https://packages.fedoraproject.org/pkgs/ffmpeg/ffmpeg-free/) 解码能力。ffmpeg 仅服务端任务需要。桌面另备 Rust stable、`xdg-desktop-portal` 和对应的 `xdg-desktop-portal-gnome` 或 `xdg-desktop-portal-kde`，核查 PipeWire / ALSA 路径。托盘不可见时仍可从应用启动器打开控制窗。
- Fedora 以 SELinux Enforcing 为验收基线。普通用户进程按 XDG 目录存储配置、模型缓存和状态，运行时走用户会话 D-Bus。遇拒绝记录 AVC 原因并修正安装路径、标签或权限，不关闭 SELinux，不要求 root 常驻或直接读取输入设备。
- 每架构产出同版本 `.deb` 与 `.rpm`，附桌面入口、模型校验和、ONNX Runtime 与第三方许可证。安装包不捆绑大 ASR 权重或 GPU 驱动。验证升级、卸载、保留用户配置和回滚。Fedora 衍生版按相同依赖与桌面能力逐项确认。

### Windows

**音频输入**　`cpal` 采用 [WASAPI](https://learn.microsoft.com/en-us/windows/win32/coreaudio/wasapi) 共享模式录麦克风，与其他录音应用共用端点。打开用户选定的输入端点，未指定时跟随系统默认输入。协商端点支持的采样率、声道布局与样本格式，将交错的 Float32 或整数样本按格式归一化、按声道布局混为单声道，再经有状态重采样输出 16 kHz。未知布局或格式应明确报错。麦克风访问被拒时结束会话并引导用户检查 Windows 麦克风隐私设置，禁止自动改用其他设备录制。

默认输入切换（跟随默认时）、拔出设备、[端点失效](https://learn.microsoft.com/en-us/windows/win32/coreaudio/recovering-from-an-invalid-device-error) 或缓冲不连续（流错误、时间戳断裂或队列溢出）时，立即作废会话 ID、停止旧流、取消请求并禁止自动落字。提示用户本次音频不完整。控制线程重新枚举端点、协商格式、重建流并重置缓冲区、重采样器和 VAD 状态，等用户重新发起录音。固定设备失效需重新选择，旧回包不能写入新会话。

**热键与落字**　使用 RegisterHotKey 注册可配置组合键，冲突时提示重绑并允许托盘触发。切换式录音不依赖松键事件。写入前复核前台 HWND、焦点、安全输入与进程令牌完整性级别。目标提权且高于本进程、无法查询或焦点改变时禁止自动写入。普通目标使用 [SendInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput) 的 Unicode 事件，检查已发送事件数。返回值和 GetLastError 无法单独识别 UIPI，部分写入须告知用户并显示全文，不重发、不要求客户端提权。分别验证 x64 / ARM64 安装包、运行库和卸载。

本地服务默认只监听回环，局域网部署由用户自行配置认证与网络隔离。远端默认 HTTPS，令牌保存在系统密钥存储，日志不记录令牌、识别文本、音频或热词。取消后删除客户端临时音频。

## 5. CI 与六道 Review & QA Gates

[工作流](../.github/workflows/cross-platform-ci.yml) 在推送、PR 与手动触发时运行。使用 [四个原生 Runner](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) `ubuntu-latest`、`ubuntu-24.04-arm`、`windows-latest`、`windows-11-arm`。uv 在服务目录创建 Python 3.13 的 `.venv`，安装测试依赖后离线执行 `pytest tests -q -m "not slow"`。模型运行时和已归一化 WAV 的 ffmpeg 解码由夹具替代，HTTP、队列、时长读取与分块逻辑真实运行。另在 Ubuntu 上用 `fedora:latest` 验证 dnf 安装、ALSA pkg-config 与同一离线套件。下载工具、镜像和依赖需要联网，测试不需要下载权重。

当前尚无 Rust 工程，选用 checkout 后的 `hashFiles('apps/desktop/Cargo.toml')` 检测，避免空工程制造构建通过的假象。首次桌面提交须包含 `Cargo.lock`，随后在四个平台执行 `cargo build`、`cargo test` 和 `cargo clippy --all-targets -- -D warnings`，均带 `--workspace --locked`。开始桌面交付后移除条件，防止清单误删导致跳过。容器测试不能验证真实桌面授权、SELinux、驱动或推理质量。

每道门由独立审校者对提交、测试记录与失败复现步骤复核。阻断问题修复后重跑，未验证的平台不得标记通过。

| Gate | 审查与通过条件 |
| --- | --- |
| 1 架构与兼容基线 | 核对本 RFC、目录白名单、原 HTTP 字段及分段参数。Apple 三目录差异为零，原离线断言全过，工作流静态检查通过 |
| 2 ASR 与 CI | 四架构和 Fedora 共五项 CI 全绿。Apple Silicon 在真实模型与三份合成音频上跑 `RUN_SLOW=1 ASR_TEST_FIXTURES=... pytest -m slow`，确认文本和 token 数一致。CUDA、ROCm 和 CPU 各做真实短句、热词、长任务、断连、无依赖和恢复测试，记录驱动、模型、延迟与停止粒度 |
| 3 Rust 音频与 VAD | 四架构构建、测试和 Clippy 通过。用同一组静音、合成语音和噪声回放逐窗比对 ONNX 参考，最大概率差 ≤1e-5，段号和切点一致。覆盖换采样率、硬切续接、短尾词、重置与模型损坏 |
| 4 Linux 桌面 | Debian / Ubuntu 与 Fedora 分别覆盖 GNOME、KDE Wayland 及可用的 X11 会话，实测绑定拒绝、IBus / Fcitx5 预编辑、焦点切换、剪贴板竞争和卡片恢复。Fedora Enforcing 下无未解决的 AVC 拒绝，危险场景零误插 |
| 5 Windows 桌面 | x64 和 ARM64 实机验证 WASAPI 共享采集、拒绝麦克风权限、44.1/48 kHz 与单/双声道到 16 kHz mono 的转换、切换默认端点、设备失效重建、缓冲断裂与旧回包丢弃。复核热键冲突、中文与非 BMP 字符、普通和提权目标、密码框、部分写入和设备拔除。无自动提权、误插或重复提交 |
| 6 发布与回归 | 全矩阵复跑。分别验证本地与远端听写、断网取消、隐私日志、包校验和、许可证、升级卸载与回滚。记录冷启动、峰值内存和端到端延迟，公开未支持组合，独立审校无阻断项后才申请发布 |
