# Local ASR Service

本地语音识别服务支持 Apple Silicon MLX、独显 Transformers 和纯 CPU 推理，提供兼容 OpenAI 的 `/v1/audio/transcriptions`、`/v1/models` 与异步会议转写任务 `/v1/jobs` 接口。

## 后端选择与跨平台启动

默认 `auto` 在 Apple Silicon 选择 MLX，在 Linux / Windows 的 PyTorch 检测到 CUDA 或 ROCm 时选择 Transformers，其余情况走 CPU。若指定 `CPU_ASR_MODEL` 则沿用 faster-whisper，否则已设置 `SHERPA_ASR_MODEL` 或默认模型目录存在时优先选择 sherpa-onnx，未部署时沿用 faster-whisper tiny。显式 `python server.py --backend cpu` 优先于 `ASR_BACKEND`。通过 uvicorn 或脚本启动时用环境变量。模型加载失败会报告错误，不会自动上传音频或切换模型。

在 `services/local-asr` 内建立局部环境。下列命令适用于 Linux 与 Windows，首次运行可能下载所选模型。Windows 可把 `.venv/bin/python` 换为 `.venv/Scripts/python.exe`。

```sh
uv venv --python 3.13
uv pip install -r requirements-base.txt
# 中文 CPU 听写推荐 Qwen3-ASR 0.6B INT8，先按下文解压模型
uv pip install "sherpa-onnx>=2.0.4"
uv run --no-project python server.py --backend sherpa
```

从 [sherpa-onnx 预训练模型说明](https://k2-fsa.github.io/sherpa/onnx/qwen3-asr/pretrained.html)下载 [INT8 包](https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25.tar.bz2)，将整包解压到用户主目录下的 `.cache/lingnan/`。默认读取其中的 `sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25`，也可把 `SHERPA_ASR_MODEL` 设为包含 `conv_frontend.onnx`、`encoder.int8.onnx`、`decoder.int8.onnx` 和 `tokenizer/` 的目录。启动不会下载权重。保留原 CPU 方案时安装 `faster-whisper>=1.2.1`，运行 `uv run --no-project python server.py --backend cpu`。

sherpa-onnx 使用 4 线程，每个 15 秒窗新建识别流。每次请求的 `context` 优先于 `prompt`。按换行或逗号拆分，仅取前 128 个 UTF-8 字节内的完整词条（含分隔符），请把重要词条放在前面。每窗最多生成 128 个 token，返回计数不含原生库移除的语言前缀，距上限 4 个 token 内保守标为残稿。时间戳对应整个窗口。

若使用独显，先在同一环境安装匹配驱动的 CUDA / ROCm PyTorch，确认 `torch.cuda.is_available()` 为真，再执行以下命令。使用 [Transformers 原生 Qwen3-ASR](https://huggingface.co/docs/transformers/model_doc/qwen3_asr) 的 `-hf` 检查点。

```sh
uv pip install "transformers>=5.27.1,<6"
uv run --no-project python server.py --backend transformers
```

非 MLX 后端的同步输入均为非空 16 kHz 单声道 PCM16 WAV。默认同步限制为 16 MiB 和 300 秒，可用 `ASR_SYNC_MAX_BYTES`、`ASR_SYNC_MAX_SECONDS` 调整。更长录音请使用 `/v1/jobs`。所有后端的异步任务都需要另装 ffmpeg。faster-whisper 同步听写的默认预算为 `min(8192, ceil(12 × 音频秒数) + 32)`，其余后端默认每秒 5 个 token。可通过 `ASR_TOKENS_PER_SEC` 覆盖速率。达到预算时 CPU 保留已解出的文字并标记 `stopped=max_tokens`。未触顶但检测到高密度或长串中文短周期复读时标记 `stopped=repetition`，同样保留残稿供核对。CPU 端按 15 秒窗解码，取消和超时在片段或窗口边界生效。未提供 CTranslate2 等原生依赖的架构可直接在客户端配置远端 ASR。客户端配置见 [Windows 与 Linux 桌面听写配置指南](../../docs/windows-and-linux.md)。

## 任务隐私与恢复

启动前建议指定独立的用户私有目录。任务包含音频、热词和转写，默认在当前工作目录的 `jobs/` 下保留，结束七天后由服务定期清理。请勿将目录放在同步盘、共享目录或版本库内。

```sh
# Linux / macOS
export ASR_JOBS_DIR="$HOME/.local/state/lingnan-voice-input/jobs"
uv run --no-project python server.py
```

```powershell
# Windows，推荐 Python 3.13+。启动后可从另一终端检查 ACL。
$env:ASR_JOBS_DIR = Join-Path $env:LOCALAPPDATA 'LingnanVoiceInput\jobs'
uv run --no-project python server.py
```

新建任务目录使用 0700，POSIX 上新文件使用 0600。Windows 需 Python 3.11.10+（3.11 系列）、3.12.4+（3.12 系列）或 3.13+ 以支持受限目录 ACL。用 `icacls "$env:LOCALAPPDATA\LingnanVoiceInput\jobs"` 核查仅所有者、管理员及系统账户获准访问。既有目录沿用原权限。升级前停止服务，确认旧目录及文件权限，只在使用原后端和原模型时恢复，若更换任务目录需先迁移原任务。

建议将 `ASR_JOBS_DIR` 显式指向仓库外的私有目录。新任务恢复会校验后端和模型配置摘要。未登记总帧数、旧版未标记原子发布的缓存和格式或长度不符的缓存均从原音频重建。重建后帧数与检查点不符或读块不完整时失败。超时或新后端达到 token 上限时任务失败，仅保留上一个完整检查点。MLX 达到上限时沿用原有截断输出，`truncated_chunks` 标识受影响块。

删除处理中任务返回 `was_processing=true` 仅表示取消已受理。等待在途调用退出，轮询原任务至 404 确认目录已清理。文件占用导致清理受阻时返回 503 和 `deleted=false`，解除占用后重试 DELETE。目录仍在但状态不可读时 GET 返回 503，也可重试 DELETE。

单个任务状态无法写入时其他任务继续运行。若连失败状态也无法保存，GET 返回 503，修复存储后重启以恢复最后的完整检查点。后台 worker 意外退出时 `/health` 返回 503 和 `status=degraded`，新任务暂不接收。

## Apple Silicon 运行环境

- Apple Silicon Mac（M1 及以上，建议 16 GB 以上统一内存）
- Python 3.11 或以上

## 安装依赖

```bash
uv venv --python 3.13
uv pip install -r requirements.txt
source .venv/bin/activate
```

## 启动与停止

```bash
# 方式一：使用脚本后台启动（默认监听 127.0.0.1:19527）
PYTHON_BIN="$PWD/.venv/bin/python" ./start.sh
./stop.sh

# 方式二：前台运行便于查看日志
uvicorn server:app --host 127.0.0.1 --port 19527
```

若需要从同一局域网下的 iPhone 访问此服务，启动时设置 `LOCAL_ASR_HOST=0.0.0.0`：

```bash
LOCAL_ASR_HOST=0.0.0.0 ./start.sh
```

## 常用环境变量

`LOCAL_ASR_HOST` 和 `LOCAL_ASR_PORT` 由 `start.sh` 读取。`python server.py` 固定监听 `127.0.0.1:19527`。直接使用 uvicorn 时通过 `--host` / `--port` 指定。

| 变量名 | 默认值 | 说明 |
| --- | --- | --- |
| `ASR_BACKEND` | `auto` | `auto` / `mlx` / `transformers` / `sherpa` / `cpu` |
| `SHERPA_ASR_MODEL` | `~/.cache/lingnan/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25` | Qwen3-ASR 0.6B INT8 解压目录 |
| `TRANSFORMERS_ASR_MODEL` | `Qwen/Qwen3-ASR-1.7B-hf` | Transformers 模型 ID 或目录 |
| `CPU_ASR_MODEL` | `tiny` | faster-whisper 多语言模型名或本地目录 |
| `MLX_ASR_MODEL` | `mlx-community/Qwen3-ASR-1.7B-8bit` | HuggingFace 模型仓库 ID 或本地模型目录路径 |
| `LOCAL_ASR_HOST` | `127.0.0.1` | 监听地址，局域网共享时设为 `0.0.0.0` |
| `LOCAL_ASR_PORT` | `19527` | 监听端口 |
| `HF_ENDPOINT` | `https://hf-mirror.com` | 可选镜像地址（例如 `https://hf-mirror.com`） |
| `PYTHON_BIN` | 自动探测 | 指定运行服务所用的 Python 可执行文件路径 |

## 健康检查

```bash
curl http://127.0.0.1:19527/v1/models
```

CPU 后端在加载 `CPU_ASR_MODEL=small` 后返回的模型 ID 为 `faster-whisper-small`。使用本地目录时只取末级目录名，不公开上级路径。修改环境变量后需重启服务以加载新模型。

## 运行单元测试

```bash
uv pip install -r requirements-test.txt
uv run --no-project --offline python -m pytest tests/ -v -m "not slow"
```
