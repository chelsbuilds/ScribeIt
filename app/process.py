#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "transformers[torch,audio] @ git+https://github.com/huggingface/transformers",
#   "torch",
#   "soundfile",
#   "librosa",
#   "numpy",
# ]
# ///
"""Transcribe a recording folder produced by the Transcribe app.

Reads <dir>/system.caf (what the Mac played: other call participants) and
<dir>/mic.caf (you), transcribes each with Cohere Transcribe 2 including word
timestamps, removes speaker-bleed from the mic track, merges both into one
speaker-labelled transcript and writes <dir>/result.json.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np

MODELS = {
    "full": "CohereLabs/cohere-transcribe-2.0",
    "nano": "CohereLabs/cohere-transcribe-2.0-nano",
}
SR = 16000
SEGMENT_SECONDS = 300      # transcribe long recordings in ~5 min pieces to bound memory
SILENCE_FLOOR = 0.003      # peak amplitude below this = nothing was recorded on that track


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def load_track(src: Path, tmp: Path) -> np.ndarray | None:
    """Decode to 16 kHz mono float32 via ffmpeg; None if missing or silent."""
    import soundfile as sf

    if not src.exists() or src.stat().st_size < 2000:
        return None
    wav = tmp / (src.stem + ".wav")
    r = subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error", "-i", str(src), "-vn", "-ac", "1", "-ar", str(SR), str(wav)],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        log(f"ffmpeg failed on {src.name}: {r.stderr.strip()}")
        return None
    audio, _ = sf.read(str(wav), dtype="float32")
    if audio.size < SR // 2 or float(np.max(np.abs(audio))) < SILENCE_FLOOR:
        return None
    return audio


def split_points(audio: np.ndarray) -> list[int]:
    """Cut near every SEGMENT_SECONDS at the quietest 100 ms within +-15 s."""
    n = len(audio)
    step, win = SEGMENT_SECONDS * SR, SR // 10
    cuts = [0]
    t = step
    while t < n - SEGMENT_SECONDS * SR // 3:
        lo, hi = max(cuts[-1] + SR, t - 15 * SR), min(n - SR, t + 15 * SR)
        seg = np.abs(audio[lo:hi])
        k = (len(seg) // win) * win
        if k == 0:
            cuts.append(t)
        else:
            energy = seg[:k].reshape(-1, win).mean(axis=1)
            cuts.append(lo + int(np.argmin(energy)) * win + win // 2)
        t = cuts[-1] + step
    cuts.append(n)
    return cuts


def transcribe(audio: np.ndarray, processor, model, device, language, mode) -> list[dict]:
    import torch

    words: list[dict] = []
    cuts = split_points(audio)
    for a, b in zip(cuts, cuts[1:]):
        piece = audio[a:b]
        if float(np.max(np.abs(piece))) < SILENCE_FLOOR:
            continue
        inputs = processor.apply_transcription_request(piece, language=language, transcript_mode=mode)
        inputs = inputs.to(device, dtype=model.dtype)
        with torch.inference_mode():
            out = model.generate(**inputs, return_alignment_logits=True)
        text = processor.decode(out.sequences, skip_special_tokens=True)
        aligned = processor.align_word_timestamps(
            text, out.alignment_logits, inputs["attention_mask"],
            language=language, audio_chunk_index=inputs["audio_chunk_index"],
        )
        offset = a / SR
        for w in aligned[0]["chunks"]:
            s, e = w["timestamp"]
            words.append({"text": w["text"], "start": s + offset, "end": e + offset})
    return words


def norm(w: str) -> str:
    return re.sub(r"[^\w]", "", w.lower())


def drop_bleed(mic: list[dict], system: list[dict], window=2.5, min_run=3) -> list[dict]:
    """Remove runs of >= min_run mic words that the system track also contains at about the same
    time (your speakers being picked up by your microphone)."""
    if not mic or not system:
        return mic
    sys_by_time = [(w["start"], norm(w["text"])) for w in system]
    flags = []
    for w in mic:
        n = norm(w["text"])
        flags.append(bool(n) and any(n == sn and abs(w["start"] - st) <= window for st, sn in sys_by_time))
    keep = [True] * len(mic)
    i = 0
    while i < len(mic):
        if flags[i]:
            j = i
            while j < len(mic) and flags[j]:
                j += 1
            if j - i >= min_run:
                for k in range(i, j):
                    keep[k] = False
            i = j
        else:
            i += 1
    return [w for w, k in zip(mic, keep) if k]


def utterances(words: list[dict], speaker: str, gap=1.2) -> list[dict]:
    out: list[dict] = []
    for w in words:
        if out and w["start"] - out[-1]["end"] <= gap:
            out[-1]["words"].append(w["text"])
            out[-1]["end"] = w["end"]
        else:
            out.append({"speaker": speaker, "start": w["start"], "end": w["end"], "words": [w["text"]]})
    return out


def join(words: list[str]) -> str:
    cjk = words and any(ord(c) > 0x2E80 for c in words[0])
    return ("" if cjk else " ").join(words)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("dir")
    p.add_argument("--model", choices=MODELS, default="full")
    p.add_argument("--language", default=None)
    p.add_argument("--mode", choices=("clean", "verbatim"), default="clean")
    args = p.parse_args()

    if not shutil.which("ffmpeg"):
        sys.exit("ffmpeg not found (brew install ffmpeg)")
    rec = Path(args.dir)
    language = args.language or None

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        tracks = {"system": load_track(rec / "system.caf", tmp), "mic": load_track(rec / "mic.caf", tmp)}
    present = {k: v for k, v in tracks.items() if v is not None}

    result = {"transcript": "", "duration": 0.0}
    if present:
        import torch
        from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor

        device = "cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu"
        log("STAGE: Loading model (the first run downloads about 4 GB, then it is cached)…")
        log(f"Loading {MODELS[args.model]} on {device}")
        processor = AutoProcessor.from_pretrained(MODELS[args.model])
        model = AutoModelForSpeechSeq2Seq.from_pretrained(MODELS[args.model]).to(device).eval()

        words = {}
        for name, audio in present.items():
            log(f"STAGE: Transcribing {'what you heard' if name == 'system' else 'your microphone'}…")
            log(f"Transcribing {name} track ({len(audio) / SR:.0f}s)")
            words[name] = transcribe(audio, processor, model, device, language, args.mode)
        result["duration"] = max(len(a) for a in present.values()) / SR

        if len(words) == 1:
            only = next(iter(words.values()))
            result["transcript"] = "\n\n".join(join(u["words"]) for u in utterances(only, "", gap=2.5))
        else:
            mic = drop_bleed(words["mic"], words["system"])
            utts = utterances(mic, "You") + utterances(words["system"], "Others")
            utts.sort(key=lambda u: u["start"])
            turns: list[dict] = []
            for u in utts:
                if turns and turns[-1]["speaker"] == u["speaker"]:
                    turns[-1]["words"] += u["words"]
                else:
                    turns.append({"speaker": u["speaker"], "words": list(u["words"])})
            result["transcript"] = "\n\n".join(f"{t['speaker']}: {join(t['words'])}" for t in turns)

    (rec / "result.json").write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
    log("done")


if __name__ == "__main__":
    main()
