# Local ASR Service

基于 Apple Silicon MLX 与 `Qwen3-ASR-1.7B-8bit` 的本地语音识别服务，提供兼容 OpenAI 的 `/v1/audio/transcriptions`、`/v1/models` 与异步会议转写任务 `/v1/jobs` 接口。

## 后端选择与跨平台启动

默认 `auto` 在 Apple Silicon 选择 MLX，在 Linux / Windows 的 PyTorch 检测到 CUDA 或 ROCm 时选择 Transformers，其他情况选择 CPU。显式 `python server.py --backend cpu` 优先于 `ASR_BACKEND`。通过 uvicorn 或脚本启动时用环境变量。模型加载失败会报告错误，不会自动上传音频或切换模型。

在 `services/local-asr` 内建立局部环境。下列命令适用于 Linux 与 Windows，首次运行可能下载所选模型。Windows 可把 `.venv/bin/python` 换为 `.venv/Scripts/python.exe`。

```sh
uv venv --python 3.13
uv pip install -r requirements-base.txt
# CPU
uv pip install "faster-whisper>=1.2.1"
uv run --no-project python server.py --backend cpu
```

若使用独显，先在同一环境安装匹配驱动的 CUDA / ROCm PyTorch，确认 `torch.cuda.is_available()` 为真，再执行以下命令。使用 [Transformers 原生 Qwen3-ASR](https://huggingface.co/docs/transformers/model_doc/qwen3_asr) 的 `-hf` 检查点。

```sh
uv pip install "transformers>=5.27.1,<6"
uv run --no-project python server.py --backend transformers
```

两种新后端的同步输入均为非空 16 kHz 单声道 PCM16 WAV。所有后端的异步任务都需要另装 ffmpeg。CPU 端按 15 秒窗解码，取消和超时在片段或窗口边界生效。未提供 CTranslate2 等原生依赖的架构可直接在客户端配置远端 ASR。更多限制见 [Phase 1 RFC](../../docs/cross-platform-phase1-rfc.md)。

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

| 变量名 | 默认值 | 说明 |
| --- | --- | --- |
| `ASR_BACKEND` | `auto` | `auto` / `mlx` / `transformers` / `cpu` |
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

## 运行单元测试

```bash
uv pip install -r requirements-test.txt
uv run --no-project --offline python -m pytest tests/ -v -m "not slow"
```
