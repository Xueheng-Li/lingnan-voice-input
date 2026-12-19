# ASR 服务部署与配置指南

Lingnan Voice Input 的所有客户端都通过标准 OpenAI 兼容语音转写接口调用 ASR 服务，因此你可以自由选择在 Apple Silicon 本机运行 MLX 服务、在独立 GPU 服务器部署 vLLM，或者接入任何兼容 `/v1/audio/transcriptions` 的自托管或云端服务。

## 1. 接口约定

客户端会向你配置的基础地址（Base URL）自动拼接以下路径：

- **同步转写**：`POST <base_url>/v1/audio/transcriptions`（`multipart/form-data`，包含 `file`、`model`，以及可选的 `context` 与 `prompt` 热词字段）
- **健康检查**：`GET <base_url>/v1/models`（返回 HTTP 200 且 `data` 数组非空）
- **异步长音频任务（可选）**：`POST <base_url>/v1/jobs` 与 `GET <base_url>/v1/jobs/{job_id}`（供 iOS 会议长录音使用）

如果服务端前置了反向代理鉴权，可在设置页填写访问令牌。客户端使用令牌时会附带 `Authorization: Bearer <token>` 请求头。

[Windows 与 Linux 客户端](windows-and-linux.md)可连接使用 CPU 或兼容 GPU 的[本地 ASR 服务](../services/local-asr/README.md)。除 `localhost`、`127.0.0.1` 和 `[::1]` 外，地址需使用 HTTPS。

在 Windows 和 Linux 上，即使设置中的令牌留空，主服务仍优先使用环境变量 `ASR_API_KEY`，包括通过 `--endpoint` 指定的地址。更换地址前，请移除或更新该变量并重启客户端。只有未设置该变量且没有为该地址保存令牌时，主服务请求才会省略 `Authorization`。

启用热词时，客户端默认向上述三个本机地址同时发送 `context` 和 `prompt`，向其他地址只发送 `prompt`。关闭热词后省略这两个字段。

## 2. 方案一：Apple Silicon 本地 MLX 服务（推荐）

`services/local-asr` 内置了基于 `mlx-audio` 与 FastAPI 的本地服务，默认加载 `mlx-community/Qwen3-ASR-1.7B-8bit`，单句转写延迟通常在数百毫秒内，且全程离线。

### 2.1 安装依赖

建议使用 Python 3.11 以上环境（例如 Conda 或系统 Python）：

```bash
cd services/local-asr
pip install -r requirements.txt
pip install "mlx-audio[stt]"
```

### 2.2 启动服务

```bash
# 本机监听（仅供本机 macOS 客户端访问）
./start.sh

# 若需要同一局域网内的 iPhone 访问，请监听 0.0.0.0
LOCAL_ASR_HOST=0.0.0.0 ./start.sh
```

首次启动会自动下载模型权重（约 2.3 GB）。如果访问 HuggingFace 较慢，可以在启动前设置：

```bash
export HF_ENDPOINT=https://hf-mirror.com
```

如果已经提前把模型权重下载到本地目录，可以直接通过 `MLX_ASR_MODEL` 指定目录路径，启动时就不会再联网拉取：

```bash
export MLX_ASR_MODEL="$HOME/models/Qwen3-ASR-1.7B-8bit"
./start.sh
```

### 2.3 验证服务健康

```bash
curl http://127.0.0.1:19527/v1/models
```

返回包含模型信息的 JSON 即说明服务就绪。

### 2.4 与 macOS 客户端联动

macOS 客户端默认指向 `http://127.0.0.1:19527`，并且支持从菜单栏直接启停本地服务。为了让客户端在任意克隆目录下都能定位到 `services/local-asr` 与正确的 Python 解释器，可以通过环境变量显式指定：

- `LINGNAN_ASR_DIR`：指向本仓库的 `services/local-asr` 绝对路径。
- `LINGNAN_ASR_PYTHON`：指向已安装 `mlx-audio` 与 `uvicorn` 的 Python 可执行文件路径。

## 3. 方案二：独立 GPU 服务器（vLLM）

如果你有一台带 NVIDIA GPU 的 Linux 服务器，并希望 macOS 与 iOS 在外出网络环境下共享同一个服务，可以使用 vLLM 启动 `Qwen/Qwen3-ASR-1.7B`：

```bash
vllm serve Qwen/Qwen3-ASR-1.7B \
  --host 0.0.0.0 \
  --port 8990 \
  --served-model-name Qwen3-ASR-1.7B
```

如需暴露到公网供 iPhone 在移动网络下使用，务必在服务前架设 HTTPS 反向代理（如 Caddy 或 Nginx）并配置 Bearer Token 校验，然后在客户端设置页填入你的 HTTPS 地址与对应 Token。

## 4. 故障切换配置（macOS 可选）

当本地 MLX 服务连续发生可恢复错误（超时或 5xx）时，macOS 客户端支持自动临时切换到备用远端端点，并在本地健康探测恢复后自动切回。可通过以下命令配置备用端点：

```bash
defaults write com.example.lingnanvoice.macos asrFallbackBaseURL "https://your-backup-asr.example.com"
```
