"""把 Silero VAD v6（silero-vad 6.2.3 pip 包 silero_vad.jit 的 16 kHz 子模型权重）转成 CoreML。

livekit 1.8.3 打包的 silero_vad.onnx 与 silero-vad 6.2.3 的 silero_vad.onnx 字节一致（sha256 1a153a22…），
这里取同一版本 jit 的 16 kHz 子模型权重，按官方 tinygrad_model.py 的前向重建 PyTorch 模块：
  reflect pad 64 → STFT conv(258,256,stride128) → 幅度谱 → 4×conv+relu → LSTMCell(128) → relu → conv1x1 → sigmoid
单步流式接口：audio_input (1, 576) = 64 context + 512 新样本，hidden_state/cell_state (1, 128)。
先与 onnx 逐窗比对（应在 1e-5 量级），再 trace → coremltools mlprogram，计算精度 FLOAT32。

用法（需 torch / coremltools / onnxruntime / silero-vad==6.2.3）：
  python3 convert_silero_coreml.py [16k_mono_test.wav]
  xcrun coremlcompiler compile \
      SileroVAD16k.mlpackage ../Resources/ --deployment-target 17.0 --platform iOS
不给 wav 时用合成信号（静音 + 噪声 + 正弦）做比对。

2026-10-03 实测（say -v Tingting 中文 + 合成信号 587 窗；真人英文 + 办公室噪声 + 键盘声 626 窗）：
  自转 CoreML vs onnx：maxAbs 4e-6，阈值 0.5 判定 100% 一致；
  FluidInference/silero-vad-coreml（v6.0.0，fp16 权重）vs onnx：maxAbs 0.82 / 0.64，判定一致 98.8% / 98.1%，未采用。
"""
import json
import wave

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
import coremltools as ct

OUT = "SileroVAD16k.mlpackage"


class SileroVAD16k(nn.Module):
    def __init__(self):
        super().__init__()
        self.stft_conv = nn.Conv1d(1, 258, kernel_size=256, stride=128, padding=0, bias=False)
        self.conv1 = nn.Conv1d(129, 128, 3, 1, 1)
        self.conv2 = nn.Conv1d(128, 64, 3, 2, 1)
        self.conv3 = nn.Conv1d(64, 64, 3, 2, 1)
        self.conv4 = nn.Conv1d(64, 128, 3, 1, 1)
        self.lstm_cell = nn.LSTMCell(128, 128)
        self.final_conv = nn.Conv1d(128, 1, 1)

    def forward(self, audio_input, hidden_state, cell_state):
        x = F.pad(audio_input.unsqueeze(1), (0, 64), mode="reflect")  # (1,1,640)
        x = self.stft_conv(x)                                          # (1,258,4)
        x = torch.sqrt(x[:, :129, :] ** 2 + x[:, 129:, :] ** 2)
        x = F.relu(self.conv1(x))
        x = F.relu(self.conv2(x))
        x = F.relu(self.conv3(x))
        x = F.relu(self.conv4(x)).squeeze(-1)                          # (1,128)
        # 手写 LSTMCell（nn.LSTMCell trace 后是 unsafe_chunk，coremltools 不支持）；门顺序 i, f, g, o 同 PyTorch
        gates = (F.linear(x, self.lstm_cell.weight_ih, self.lstm_cell.bias_ih)
                 + F.linear(hidden_state, self.lstm_cell.weight_hh, self.lstm_cell.bias_hh))
        i = torch.sigmoid(gates[:, 0:128])
        f = torch.sigmoid(gates[:, 128:256])
        g = torch.tanh(gates[:, 256:384])
        o = torch.sigmoid(gates[:, 384:512])
        c = f * cell_state + i * g
        h = o * torch.tanh(c)
        y = torch.sigmoid(self.final_conv(F.relu(h).unsqueeze(-1)))    # (1,1,1)
        prob = y.reshape(1, 1)
        return prob, h, c


import pathlib
import silero_vad

_SILERO_DATA_DIR = pathlib.Path(silero_vad.__file__).resolve().parent / "data"
JIT = str(_SILERO_DATA_DIR / "silero_vad.jit")
# silero_vad_16k.safetensors 与 jit/onnx 的权重不一致（实测各层差到数个单位），以 jit 的 16 kHz 子模型权重为准
JIT_TO_OURS = {"stft.forward_basis_buffer": "stft_conv.weight",
               **{f"encoder.{i}.reparam_conv.{p}": f"conv{i + 1}.{p}" for i in range(4) for p in ("weight", "bias")},
               **{f"decoder.rnn.{p}": f"lstm_cell.{p}" for p in ("weight_ih", "weight_hh", "bias_ih", "bias_hh")},
               "decoder.decoder.2.weight": "final_conv.weight", "decoder.decoder.2.bias": "final_conv.bias"}


def load_model():
    m = SileroVAD16k()
    sd = torch.jit.load(JIT)._model.state_dict()
    m.load_state_dict({ours: sd[k].float() for k, ours in JIT_TO_OURS.items()})
    m.eval()
    return m


ONNX = str(_SILERO_DATA_DIR / "silero_vad.onnx")


def read_test_audio(path=None):
    if path:
        with wave.open(path) as w:
            assert w.getframerate() == 16000 and w.getnchannels() == 1 and w.getsampwidth() == 2
            return np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32) / 32767.0
    rng = np.random.default_rng(0)
    t = np.arange(16000) / 16000
    parts = [np.zeros(16000), rng.standard_normal(16000) * 0.02, 0.3 * np.sin(2 * np.pi * 440 * t),
             rng.standard_normal(32000) * 0.1, np.zeros(16000)]
    return np.concatenate(parts).astype(np.float32)


def onnx_reference(audio):
    import onnxruntime as ort
    sess = ort.InferenceSession(ONNX, providers=["CPUExecutionProvider"])
    state = np.zeros((2, 1, 128), np.float32)

    def step(x, h, c):
        nonlocal state
        p, state = sess.run(None, {"input": x, "state": state, "sr": np.array(16000, np.int64)})
        return float(p.item()), h, c

    return stream(step, audio)


def stream(step, audio):
    h = np.zeros((1, 128), np.float32)
    c = np.zeros((1, 128), np.float32)
    ctx = np.zeros((1, 64), np.float32)
    out = []
    for i in range(len(audio) // 512):
        x = np.concatenate([ctx, audio[i * 512:(i + 1) * 512][None]], 1).astype(np.float32)
        p, h, c = step(x, h, c)
        ctx = x[:, -64:]
        out.append(p)
    return np.array(out)


def report(name, a, b):
    d = np.abs(a - b)
    print(f"{name}: windows={len(a)} maxAbs={d.max():.2e} meanAbs={d.mean():.2e} "
          f"agree@0.5={np.mean((a >= .5) == (b >= .5)) * 100:.2f}%")
    return {"maxAbs": float(d.max()), "meanAbs": float(d.mean()),
            "agreeAt0_5": float(np.mean((a >= .5) == (b >= .5)))}


if __name__ == "__main__":
    import sys
    model = load_model()
    audio = read_test_audio(sys.argv[1] if len(sys.argv) > 1 else None)
    ref = onnx_reference(audio)

    def torch_step(x, h, c):
        with torch.no_grad():
            p, h2, c2 = model(torch.from_numpy(x), torch.from_numpy(h), torch.from_numpy(c))
        return float(p.item()), h2.numpy(), c2.numpy()

    summary = {"torch": report("torch(jit weights) vs onnx", stream(torch_step, audio), ref)}

    ex = (torch.zeros(1, 576), torch.zeros(1, 128), torch.zeros(1, 128))
    traced = torch.jit.trace(model, ex)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="audio_input", shape=(1, 576), dtype=np.float32),
                ct.TensorType(name="hidden_state", shape=(1, 128), dtype=np.float32),
                ct.TensorType(name="cell_state", shape=(1, 128), dtype=np.float32)],
        outputs=[ct.TensorType(name="vad_output", dtype=np.float32),
                 ct.TensorType(name="new_hidden_state", dtype=np.float32),
                 ct.TensorType(name="new_cell_state", dtype=np.float32)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT32,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.short_description = ("Silero VAD v6 (silero-vad 6.2.3, 16 kHz) streaming step: "
                                 "64-sample context + 512-sample window, LSTM state in/out. MIT License.")
    mlmodel.author = "Silero Team (model, MIT); converted for Voice2Text"
    mlmodel.license = "MIT"
    mlmodel.version = "6.2.3"
    mlmodel.save(OUT)

    for cu_name, cu in [("CPU_ONLY", ct.ComputeUnit.CPU_ONLY), ("ALL", ct.ComputeUnit.ALL)]:
        cm = ct.models.MLModel(OUT, compute_units=cu)

        def cm_step(x, h, c):
            r = cm.predict({"audio_input": x, "hidden_state": h, "cell_state": c})
            return (float(np.asarray(r["vad_output"]).reshape(-1)[0]),
                    np.asarray(r["new_hidden_state"], np.float32).reshape(1, 128),
                    np.asarray(r["new_cell_state"], np.float32).reshape(1, 128))

        probs = stream(cm_step, audio)
        summary[f"coreml_{cu_name}"] = report(f"coreml[{cu_name}] vs onnx", probs, ref)

    print(json.dumps(summary, indent=1))
