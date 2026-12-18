# Local MLX ASR Service

基于 Apple Silicon MLX 与 `Qwen3-ASR-1.7B-8bit` 的本地语音识别服务，提供兼容 OpenAI 的 `/v1/audio/transcriptions`、`/v1/models` 与异步会议转写任务 `/v1/jobs` 接口。

## 运行环境

- Apple Silicon Mac（M1 及以上，建议 16 GB 以上统一内存）
- Python 3.11 或以上

## 安装依赖

```bash
pip install -r requirements.txt
pip install "mlx-audio[stt]"
```

## 启动与停止

```bash
# 方式一：使用脚本后台启动（默认监听 127.0.0.1:19527）
./start.sh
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
| `MLX_ASR_MODEL` | `mlx-community/Qwen3-ASR-1.7B-8bit` | HuggingFace 模型仓库 ID 或本地模型目录路径 |
| `LOCAL_ASR_HOST` | `127.0.0.1` | 监听地址，局域网共享时设为 `0.0.0.0` |
| `LOCAL_ASR_PORT` | `19527` | 监听端口 |
| `HF_ENDPOINT` | 无 | 可选镜像地址（例如 `https://hf-mirror.com`） |
| `PYTHON_BIN` | 自动探测 | 指定运行服务所用的 Python 可执行文件路径 |

## 健康检查

```bash
curl http://127.0.0.1:19527/v1/models
```

## 运行单元测试

```bash
pytest tests/ -v
```
