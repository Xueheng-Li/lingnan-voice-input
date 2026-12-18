# Local Speaker Diarization Service（可选）

面向会议录音的本地说话人识别服务，默认监听 `127.0.0.1:19528`。服务采用「先转写、后对齐」契约，为已生成的会议分段补充说话人标签，不会改写既有转写文本。

如果只需要语音输入法与基础会议转写，可以跳过本服务，不影响主应用使用。

## 安装依赖

需要系统已安装 `ffmpeg`（`brew install ffmpeg`）与 Python 3.11 以上环境：

```bash
pip install -r requirements.txt
```

## 准备模型权重

本仓库不包含大体积模型权重文件，请按需要自行下载并放置于 `services/diarization/models/` 或通过环境变量指定路径：

- **Nemotron 引擎（默认）**：下载 `mlx-community/Nemotron-3-Diarization` 到 `services/diarization/models/Nemotron-3-Diarization`，或设置 `DIARIZATION_NEMOTRON_MODEL`。
- **CAM++ 声纹嵌入（可选合并）**：准备 `3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx`，设置 `DIARIZATION_CAMPP_ONNX`。

## 启动与停止

```bash
./start.sh
./stop.sh
```

健康检查：

```bash
curl http://127.0.0.1:19528/health
```

## 运行单元测试

```bash
pytest tests/ -v
```
