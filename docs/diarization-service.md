# 本地说话人识别服务指南（可选）

`services/diarization` 是一个独立的本地 FastAPI 服务，用于为会议录音区分不同说话人。该服务为可选项，不启动也不影响日常语音输入与会议文字转写。

## 1. 工作契约

服务采用「先转写、后对齐」设计：

1. 客户端先通过 ASR 服务生成带时间戳的会议转写分段。
2. 当用户触发「识别说话人」或开启录音后自动识别时，客户端把会议音频和分段时间戳列表提交给 `POST /v1/audio/diarize`。
3. 服务端在后台任务队列完成说话人分割与聚类后，返回每个分段索引对应的说话人标识（例如 `SPEAKER_00`、`SPEAKER_01`）。
4. 客户端按分段索引合并标签，不会改动原有的转写文字与时间戳。

## 2. 安装依赖

需要 `ffmpeg` 用于音频解码以及 Python 3.11 以上环境：

```bash
brew install ffmpeg
cd services/diarization
pip install -r requirements.txt
```

## 3. 模型准备

模型权重体积较大（约 200 MB 以上），没有包含在 Git 仓库中。你可以下载 `mlx-community/Nemotron-3-Diarization` 并放置到以下任一位置：

- `services/diarization/models/Nemotron-3-Diarization`
- `~/models/nemotron-3-diarization`
- 或通过环境变量 `DIARIZATION_NEMOTRON_MODEL` 指定自定义目录。

若需要跨分段声纹合并增强，可以额外准备 CAM++ ONNX 模型并通过 `DIARIZATION_CAMPP_ONNX` 指定路径。

## 4. 启动与测试

```bash
cd services/diarization
./start.sh

# 验证健康状态
curl http://127.0.0.1:19528/health

# 运行单元测试（不依赖 GPU 或真实权重）
pytest tests/ -v
```

客户端配置：

- **macOS**：默认连接 `http://127.0.0.1:19528`，无需修改。
- **iOS**：在设置页的「说话人识别服务地址」填入运行该服务的 Mac 局域网地址（例如 `http://<Mac-LAN-IP>:19528`），启动服务时设置 `DIARIZATION_HOST=0.0.0.0`。
