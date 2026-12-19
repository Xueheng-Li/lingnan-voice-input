"""Native Transformers Qwen3-ASR checkpoint, on CUDA or ROCm PyTorch."""
from .base import StopCheck, Transcript

engine = "transformers"
owner = "local-transformers"
model_id = "Qwen3-ASR-1.7B"
default_repo = "Qwen/Qwen3-ASR-1.7B-hf"
model_env = "TRANSFORMERS_ASR_MODEL"


def gpu_available() -> bool:
    try:
        import torch
        # PyTorch exposes ROCm via the same API and device names as CUDA.
        return torch.cuda.is_available()
    except (ImportError, OSError, RuntimeError):
        return False


def load(repo: str):
    if not gpu_available():
        raise RuntimeError("Install CUDA/ROCm PyTorch with a visible GPU or set ASR_BACKEND=cpu")
    try:
        import torch
        from transformers import AutoModelForMultimodalLM, AutoProcessor
    except (ImportError, OSError) as exc:
        raise RuntimeError("Install transformers>=5.27.1 with Qwen3-ASR support") from exc
    processor = AutoProcessor.from_pretrained(repo)
    model = AutoModelForMultimodalLM.from_pretrained(repo, dtype=torch.float16)
    return processor, model.to("cuda").eval()


def infer(loaded, path, *, max_tokens, deadline_s, cancel, system_prompt):
    import soundfile as sf
    from transformers import StoppingCriteriaList

    stop = StopCheck(deadline_s, cancel)
    if stop():
        return Transcript("", [], 0, stop.reason)
    processor, model = loaded
    samples, sr = sf.read(path, dtype="float32")
    inputs = processor.apply_transcription_request(
        audio=samples, prompt=system_prompt, return_tensors="pt"
    ).to(model.device, model.dtype)
    if stop():
        return Transcript("", [], 0, stop.reason)
    output = model.generate(**inputs, do_sample=False, max_new_tokens=max_tokens,
                            stopping_criteria=StoppingCriteriaList([stop]))
    generated = output[:, inputs["input_ids"].shape[1]:]
    n = generated.shape[1]
    text = processor.decode(generated, return_format="transcription_only")[0]
    segments = [{"start": 0.0, "end": len(samples) / sr, "text": text}]
    reason = stop.reason or ("max_tokens" if n >= max_tokens else "eos")
    return Transcript(text, segments, n, reason)
