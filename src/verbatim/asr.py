"""Speech-to-text engines. Heavy ML imports happen inside the functions so the CLI starts fast."""

from __future__ import annotations

import re
from pathlib import Path

from .audio import load_stereo
from .config import ASR_MODELS, VIBEVOICE_CHUNK_MIN
from .transcript import Segment

VIBEVOICE_SR = 24_000
_NON_SPEECH = re.compile(r"[\[(][^\])]*[\])]")  # [Music], (Silence), ...


def max_tokens_for(seconds: float) -> int:
    """Token budget for one VibeVoice pass: generous for real speech, short enough to cut off a loop."""
    return int(min(32768, 256 + 12 * seconds))


def transcribe(path: Path, engine: str, context: str = "") -> list[Segment]:
    """Transcribe a file. `context` (title, names, jargon) biases spelling where the engine supports it."""
    if engine == "vibevoice":
        return _vibevoice(path, context)
    if engine == "parakeet":
        return _parakeet(path)
    if engine == "whisper":
        return _whisper(path, context)
    raise ValueError(f"unknown engine {engine!r}; choose from {list(ASR_MODELS)}")


ENCODER_WINDOW_S = 60  # encode audio in 1-min windows: peak memory no longer grows with pass length
ENCODER_CONTEXT_S = 2  # extra audio on each side of a window, cropped after encoding
ENCODER_HOP = 3200  # samples (24 kHz) per speech-feature frame


def _windowed_encoder(model):
    """Wrap model.encode_speech so long passes are encoded window by window (same features, less memory)."""
    import mlx.core as mx

    full = model.encode_speech
    win, ctx = ENCODER_WINDOW_S * VIBEVOICE_SR, ENCODER_CONTEXT_S * VIBEVOICE_SR

    def encode(speech, verbose: bool = False):
        n = speech.shape[-1]
        if n <= win + 2 * ctx:
            return full(speech, verbose=verbose)
        parts = []
        for start in range(0, n, win):
            a, b = max(0, start - ctx), min(n, start + win + ctx)
            feats = full(speech[..., a:b])
            lo = (start - a) // ENCODER_HOP
            hi = lo + -(-(min(start + win, n) - start) // ENCODER_HOP)  # ceil: frames for this window
            parts.append(feats[:, lo:hi])
            mx.eval(parts[-1])
            mx.clear_cache()
        return mx.concatenate(parts, axis=1)

    return encode


def _vibevoice(path: Path, context: str) -> list[Segment]:
    """Diarized ASR. Speaker ids restart per chunk, so later chunks get a `/pN` suffix."""
    import mlx.core as mx
    from mlx_audio.stt import load

    model = load(ASR_MODELS["vibevoice"])
    model.encode_speech = _windowed_encoder(model)
    mono = load_stereo(path, VIBEVOICE_SR).mean(axis=1)
    step = int(VIBEVOICE_CHUNK_MIN * 60 * VIBEVOICE_SR)
    segments: list[Segment] = []
    try:
        for part, start in enumerate(range(0, len(mono), step)):
            offset = start / VIBEVOICE_SR
            chunk = mx.array(mono[start : start + step])
            # Fast speech is ~5 tokens/s incl. the JSON framing; the cap stops a repetition loop
            # ("this is a test. this is a test. …") from running for many minutes.
            cap = max_tokens_for(len(mono[start : start + step]) / VIBEVOICE_SR)
            kwargs = dict(sampling_rate=VIBEVOICE_SR, context=context or None, max_tokens=cap)
            result = model.generate(chunk, **kwargs)
            if not result.segments:  # looped until the cap (output cut off, unparseable): retry with a penalty
                result = model.generate(chunk, **kwargs, repetition_penalty=1.15)
            for s in result.segments or []:
                text = (s.get("text") or s.get("content") or "").strip()
                if not text or _NON_SPEECH.fullmatch(text):
                    continue
                speaker = str(s.get("speaker_id", s.get("speaker", "")))
                if part:
                    speaker = f"{speaker}/p{part + 1}"
                segments.append(Segment(float(s["start"]) + offset, float(s["end"]) + offset, text, speaker))
    finally:
        del model
        mx.clear_cache()  # free the ASR model before the summary model loads
    return segments


def _parakeet(path: Path) -> list[Segment]:
    from parakeet_mlx import from_pretrained

    model = from_pretrained(ASR_MODELS["parakeet"])
    result = model.transcribe(str(path), chunk_duration=120.0, overlap_duration=15.0)
    return [Segment(s.start, s.end, s.text.strip()) for s in result.sentences if s.text.strip()]


def _whisper(path: Path, context: str) -> list[Segment]:
    import mlx_whisper

    result = mlx_whisper.transcribe(
        str(path),
        path_or_hf_repo=ASR_MODELS["whisper"],
        initial_prompt=context or None,
        condition_on_previous_text=False,
    )
    return [Segment(s["start"], s["end"], s["text"].strip()) for s in result["segments"] if s["text"].strip()]
