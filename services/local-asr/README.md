# Local ASR Service

本地语音识别服务提供 OpenAI 兼容的 `/v1/audio/transcriptions` 和 `/v1/models`，另有 `/v1/jobs` 用于异步转写长录音。[Windows 与 Linux 客户端](../../docs/windows-and-linux.md)使用同步接口。已有兼容服务时，可以直接在客户端填入地址和模型名。

## 选择识别方式

| 运行环境 | 推理后端 | 启动参数 | 默认模型名 |
| --- | --- | --- | --- |
| Apple Silicon | MLX · Qwen3-ASR-1.7B-8bit | `--backend mlx` | `Qwen3-ASR-1.7B` |
| CPU | sherpa-onnx · Qwen3-ASR 0.6B INT8 | `--backend sherpa` | `Qwen3-ASR-0.6B-int8` |
| 兼容的独立显卡 | Transformers · Qwen3-ASR-1.7B | `--backend transformers` | `Qwen3-ASR-1.7B` |
| CPU 另一选择 | faster-whisper | `--backend cpu` | `faster-whisper-tiny` |

`--backend` 优先于 `ASR_BACKEND`，默认值为 `auto`。自动选择时，Apple Silicon 使用 MLX，Windows 和 Linux 在 PyTorch 检测到可用 GPU 时使用 Transformers。其余情况进入 CPU 分支。设置了 `CPU_ASR_MODEL` 时使用 faster-whisper，否则若已指定 `SHERPA_ASR_MODEL` 或默认模型目录存在，则使用 sherpa-onnx，其余使用 faster-whisper。

`auto` 只选择后端。请先安装相应依赖，模型加载失败时服务会报告错误。更换推理后端需重启服务，客户端请求中的 `model` 不会切换已加载的模型。

## 启动前准备

以下命令均在源码的 `services/local-asr` 目录执行。

服务启动时会准备异步任务目录。任务中可能包含录音、热词和转写。建议在启动服务的终端中指定仓库外的私有目录，避开同步盘和共享目录。已有目录请先检查权限。

**macOS / Linux**

```sh
export ASR_JOBS_DIR="$HOME/.local/state/lingnan-voice-input/jobs"
```

**Windows PowerShell**

```powershell
$env:ASR_JOBS_DIR = Join-Path $env:LOCALAPPDATA 'LingnanVoiceInput\jobs'
```

下面四种方式任选一种。除需要预先解压模型的 sherpa-onnx 外，首次运行可能需要联网下载权重。

### 1. Apple Silicon Mac 上使用 MLX

需要 Apple Silicon Mac（M1 及以上，建议 16 GB 以上统一内存）和 Python 3.11+。

```bash
pip install -r requirements.txt
pip install "mlx-audio[stt]"
```

使用脚本在后台启动服务，默认监听 `127.0.0.1:19527`。可在 `server.log` 查看模型加载进度，用 `./stop.sh` 停止服务。

```bash
./start.sh
```

也可以在前台运行，便于直接查看日志。

```bash
uvicorn server:app --host 127.0.0.1 --port 19527
```

若需要从同一局域网下的 iPhone 访问此服务，启动时设置 `LOCAL_ASR_HOST=0.0.0.0`。请仅在可信网络中使用。

```bash
LOCAL_ASR_HOST=0.0.0.0 ./start.sh
```

Windows 与 Linux 客户端连接另一台电脑时需使用 HTTPS。

### Windows 与 Linux 的 Python 环境

以下三种方案使用 uv。在 `services/local-asr` 中创建一次虚拟环境，已有可用的 `.venv` 时直接复用。Windows 推荐 Python 3.13。请先确认系统和架构有相应的原生依赖，尤其是 ARM64 上的 PyTorch、sherpa-onnx 和 CTranslate2。

```sh
uv venv --python 3.13
```

### 2. 在 CPU 上使用 sherpa-onnx

按 [sherpa-onnx 模型说明](https://k2-fsa.github.io/sherpa/onnx/qwen3-asr/pretrained.html)下载 [Qwen3-ASR 0.6B INT8 模型包](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2)，解压到用户主目录的 `.cache/lingnan/`，保留包内的顶层文件夹。也可将 `SHERPA_ASR_MODEL` 设为包含 `conv_frontend.onnx`、`encoder.int8.onnx`、`decoder.int8.onnx` 和 `tokenizer/` 的目录。服务不会自动下载此模型。

```sh
uv pip install -r requirements-base.txt "sherpa-onnx>=2.0.4"
uv run --no-project python server.py --backend sherpa
```

请把重要的人名和术语放在热词库开头。客户端最多保存 8192 个字素，sherpa-onnx 按换行或逗号拆分，只从开头选取 128 个 UTF-8 字节以内的完整词条（含分隔符）。词库较长时，末尾新增的词可能不会参与识别。

### 3. 在兼容 GPU 上使用 Transformers

在当前 `.venv` 中安装与系统、显卡和驱动匹配的 [PyTorch](https://pytorch.org/get-started/locally/)（CUDA 或 ROCm）。下例让 uv 自动选择 PyTorch 包，已有匹配版本时跳过第二行。CUDA 和 ROCm 都通过 `torch.cuda.is_available()` 检查。请确认最后一行输出 `True`。

```sh
uv pip install -r requirements-base.txt
uv pip install torch --torch-backend auto
uv run --no-project python -c "import torch; print(torch.cuda.is_available())"
```

再安装支持 [Qwen3-ASR](https://huggingface.co/docs/transformers/model_doc/qwen3_asr) 的 Transformers，使用 `-hf` 检查点启动。

```sh
uv pip install "transformers>=5.27.1,<6"
uv run --no-project python server.py --backend transformers
```

### 4. 在 CPU 上使用 faster-whisper

```sh
uv pip install -r requirements-base.txt "faster-whisper>=1.2.1"
uv run --no-project python server.py --backend cpu
```

默认加载多语言模型 `tiny`。要改用 `small`，请在启动前将 `CPU_ASR_MODEL` 设为 `small`，服务报告的模型名为 `faster-whisper-small`。指定本地模型目录时只显示末级目录名。

## 检查服务

前台运行时保持终端打开，另开终端执行下列命令，也可直接在浏览器中访问这两个地址。

```sh
curl http://127.0.0.1:19527/v1/models
curl http://127.0.0.1:19527/health
```

在 `data` 中找到模型的 `id`，填入客户端。健康检查接口 `/health` 返回 `engine` 和 `status`。模型名只表示服务对外报告的名称，实际听写请再用一句话验证。前台服务用 `Ctrl+C` 停止。若 Linux 提示缺少 libsndfile，可安装 Debian / Ubuntu 的 `libsndfile1` 或 Fedora 的 `libsndfile`。

## 接口与可选配置

非 MLX 后端的同步输入为非空的 16 kHz 单声道 PCM16 WAV，默认上限 16 MiB、300 秒，可通过 `ASR_SYNC_MAX_BYTES` 和 `ASR_SYNC_MAX_SECONDS` 调整。热词优先使用 `context`，也接受 `prompt`。桌面听写会将长段分批请求同步接口。异步任务另需安装 ffmpeg。

同步转写默认输出上限为 `min(8192, ceil(每秒速率 × 音频秒数) + 32)`。faster-whisper 默认为每秒 12 个 token，其他后端为 5 个，可用 `ASR_TOKENS_PER_SEC` 调整。两种 CPU 方案按 15 秒窗口解码，超时和取消在片段或窗口边界生效。sherpa-onnx 使用 4 个线程，每窗新建识别流，时间戳对应整个窗口。每窗最多生成 128 个 token，因返回计数不含语言前缀，距上限 4 个 token 以内也按达到上限处理。遇到 `stopped=max_tokens` 或 `stopped=repetition`，请将已返回的文字作为残稿核对。

`python server.py` 固定监听 `127.0.0.1:19527`。`start.sh` 读取下表中的监听地址和端口，直接启动 uvicorn 时用 `--host` 和 `--port`。修改环境变量后需重启服务。

| 环境变量 | 默认值 | 用途 |
| --- | --- | --- |
| `ASR_BACKEND` | `auto` | 推理后端 |
| `MLX_ASR_MODEL` | `mlx-community/Qwen3-ASR-1.7B-8bit` | MLX 权重仓库或本地目录 |
| `SHERPA_ASR_MODEL` | `~/.cache/lingnan/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25` | INT8 模型解压目录 |
| `TRANSFORMERS_ASR_MODEL` | `Qwen/Qwen3-ASR-1.7B-hf` | Transformers 权重仓库或本地目录 |
| `CPU_ASR_MODEL` | `tiny` | faster-whisper 模型名或本地目录 |
| `LOCAL_ASR_HOST` / `LOCAL_ASR_PORT` | `127.0.0.1` / `19527` | 脚本监听地址和端口 |
| `PYTHON_BIN` | 自动探测 | 启动脚本使用的 Python |
| `HF_ENDPOINT` | `https://hf-mirror.com` | Hugging Face 镜像地址 |
| `ASR_JOBS_DIR` | 工作目录的 `jobs/` | 异步任务目录 |
| `ASR_JOB_RETENTION_DAYS` | `7` | 完成或失败后保留天数，服务定期清理 |

## 异步任务与恢复

新建任务目录使用 0700，POSIX 新文件使用 0600。Windows 受限目录 ACL 需要 Python 3.11.10+（3.11 系列）、3.12.4+（3.12 系列）或 3.13+。可用 `icacls "$env:LOCALAPPDATA\LingnanVoiceInput\jobs"` 核查仅所有者、管理员和系统账户可访问。已有目录沿用原权限。

| 现象 | 下一步 |
| --- | --- |
| 升级服务或迁移目录 | 先停服，核对原目录及文件权限，再迁移任务。用原后端和原模型恢复，新任务会校验后端和模型配置摘要。 |
| 缓存重建后仍失败 | 缺总帧数、旧版未标记原子发布或格式、长度不符的缓存会从原音频重建。若重建后帧数与检查点不符或读块不完整，检查原音频并重新提交。 |
| 超时或达到输出上限 | 仅保留上一个完整检查点。MLX 达到上限时保留截断输出，请核对 `truncated_chunks` 标出的块。 |
| DELETE 返回 `was_processing=true` | 取消请求已受理，等待在途调用退出。轮询原任务至 404，确认清理完成。 |
| DELETE 返回 503 和 `deleted=false` | 解除文件占用后重试 DELETE。目录仍在但状态不可读时，GET 也会返回 503，可重试 DELETE。 |
| 无法写入状态，GET 返回 503 | 单个任务写入失败不影响其他任务。若连失败状态也无法保存，修复存储后重启，从最后的完整检查点恢复。 |
| `/health` 返回 503 和 `status=degraded` | 后台任务异常退出，暂停接收新任务。检查日志，排除故障后重启。 |

## 离线测试

在本目录安装测试依赖。测试无需 GPU 或真实模型权重。

```sh
python -m pip install -r requirements-test.txt
python -m pytest tests/ -v -m "not slow"
```

使用 uv 的环境可改用以下命令。

```sh
uv pip install -r requirements-test.txt
uv run --no-project --offline python -m pytest tests/ -v -m "not slow"
```
