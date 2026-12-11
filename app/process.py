#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "transformers[torch,audio] @ git+https://github.com/huggingface/transformers",
#   "torch",
#   "soundfile",
#   "librosa",
#   "numpy",
#   "sherpa-onnx",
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
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

import numpy as np

MODELS = {
    "full": "CohereLabs/cohere-transcribe-2.0",
    "nano": "CohereLabs/cohere-transcribe-2.0-nano",
}
SR = 16000
SEGMENT_SECONDS = 300      # transcribe long recordings in ~5 min pieces to bound memory
SPK_THRESHOLD = 0.6        # clustering threshold: lower = more speakers. Leans high: merging is easier than splitting
MODELS_DIR = Path.home() / "Documents" / "ScribeIt" / "models"
_GH = "https://github.com/k2-fsa/sherpa-onnx/releases/download"
SEG_URL = f"{_GH}/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2"
EMB_URL = f"{_GH}/speaker-recongition-models/wespeaker_en_voxceleb_resnet34_LM.onnx"
VOICE_PROFILE = Path(os.environ.get("SCRIBEIT_VOICE_PROFILE") or Path.home() / "Documents" / "ScribeIt" / "voices" / "me.json")
MATCH_THRESHOLD = 0.5      # cosine similarity between a voice in the recording and your saved voiceprint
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


def _fetch(url: str, dest: Path):
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    with urllib.request.urlopen(url, timeout=60) as r, open(tmp, "wb") as f:
        shutil.copyfileobj(r, f)
    tmp.rename(dest)


def speaker_models() -> tuple[str, str]:
    """Small open models (about 31 MB total), downloaded once into ~/Documents/ScribeIt/models."""
    seg = MODELS_DIR / "pyannote-segmentation-3-0" / "model.onnx"
    emb = MODELS_DIR / "wespeaker_en_voxceleb_resnet34_LM.onnx"
    if not seg.exists():
        log("STAGE: Downloading speaker models (one time, about 31 MB)…")
        archive = MODELS_DIR / "seg.tar.bz2"
        _fetch(SEG_URL, archive)
        with tarfile.open(archive) as t:
            for m in t.getmembers():
                if m.isfile() and m.name.endswith("/model.onnx"):
                    seg.parent.mkdir(parents=True, exist_ok=True)
                    seg.write_bytes(t.extractfile(m).read())
        archive.unlink()
    if not emb.exists():
        _fetch(EMB_URL, emb)
    return str(seg), str(emb)


def diarize(audio: np.ndarray, threshold: float, num_speakers: int = -1) -> list[tuple[float, float, int]]:
    """Return (start, end, speaker_index) turns for one track."""
    import sherpa_onnx

    seg, emb = speaker_models()
    cfg = sherpa_onnx.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=seg), num_threads=4),
        embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=emb, num_threads=4),
        clustering=sherpa_onnx.FastClusteringConfig(num_clusters=num_speakers, threshold=threshold),
        min_duration_on=0.3, min_duration_off=0.5,
    )
    sd = sherpa_onnx.OfflineSpeakerDiarization(cfg)
    return [(s.start, s.end, s.speaker) for s in sd.process(audio).sort_by_start_time()]


_extractor = None


def _extractor_get():
    global _extractor
    if _extractor is None:
        import sherpa_onnx

        _, emb = speaker_models()
        _extractor = sherpa_onnx.SpeakerEmbeddingExtractor(
            sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=emb, num_threads=2))
    return _extractor


def embed(chunk: np.ndarray) -> np.ndarray | None:
    """Unit-length voiceprint vector for a chunk of 16 kHz audio (None if too short)."""
    if len(chunk) < int(SR * 0.8):
        return None
    ext = _extractor_get()
    st = ext.create_stream()
    st.accept_waveform(sample_rate=SR, waveform=chunk.astype(np.float32))
    st.input_finished()
    if not ext.is_ready(st):
        return None
    v = np.array(ext.compute(st), dtype=np.float32)
    return v / (np.linalg.norm(v) + 1e-9)


def mean_unit(vs: list[np.ndarray]) -> np.ndarray:
    m = np.mean(vs, axis=0)
    return m / (np.linalg.norm(m) + 1e-9)


def voice_of(audio: np.ndarray, turns: list[tuple[float, float, int]], speaker: int, max_seconds=40.0):
    """Average voiceprint of one diarized speaker (longest turns first, capped for speed)."""
    mine = sorted([(a, b) for a, b, sp in turns if sp == speaker], key=lambda t: t[0] - t[1])
    vs, used = [], 0.0
    for a, b in mine:
        v = embed(audio[int(a * SR):int(b * SR)])
        if v is not None:
            vs.append(v)
            used += b - a
        if used >= max_seconds:
            break
    return mean_unit(vs) if vs else None


def load_profile() -> np.ndarray | None:
    try:
        return np.array(json.loads(VOICE_PROFILE.read_text())["embedding"], dtype=np.float32)
    except Exception:
        return None


def enroll(src: Path) -> dict:
    """Build your voiceprint from a recording of you talking alone. Saves it only if it looks reliable."""
    with tempfile.TemporaryDirectory() as td:
        audio = load_track(src, Path(td))
    if audio is None:
        return {"ok": False, "message": "I couldn't hear anything. Check your microphone and try again."}
    win, hop = 4 * SR, 2 * SR
    chunks = [audio[i:i + win] for i in range(0, max(1, len(audio) - win + 1), hop)]
    rms = np.array([float(np.sqrt(np.mean(c ** 2))) for c in chunks])
    floor = max(0.004, 0.3 * float(np.median(rms[rms > 0])) if np.any(rms > 0) else 0.004)
    vs = [v for c, r in zip(chunks, rms) if r >= floor and (v := embed(c)) is not None]
    voiced = len(vs) * 2 + 2
    if voiced < 15:
        return {"ok": False, "message": f"I only heard about {voiced} seconds of speech. Read the whole passage, a bit closer to the mic."}
    m = mean_unit(vs)
    consistency = float(np.median([float(v @ m) for v in vs]))
    if consistency < 0.6:
        return {"ok": False, "message": "That sounded like more than one voice, or too much background noise. Try again somewhere quiet, alone."}
    VOICE_PROFILE.parent.mkdir(parents=True, exist_ok=True)
    VOICE_PROFILE.write_text(json.dumps({
        "embedding": [round(float(x), 6) for x in m], "created": __import__("datetime").datetime.now().isoformat(timespec="seconds"),
        "seconds": voiced, "consistency": round(consistency, 3)}))
    return {"ok": True, "message": f"Voice saved ({voiced} seconds of speech)."}


def assign_speakers(words: list[dict], turns: list[tuple[float, float, int]]) -> None:
    """Give each word the speaker whose turn overlaps it most (nearest turn if none overlap)."""
    for w in words:
        best, best_ov = None, 0.0
        for a, b, sp in turns:
            ov = min(w["end"], b) - max(w["start"], a)
            if ov > best_ov:
                best, best_ov = sp, ov
        if best is None and turns:
            mid = (w["start"] + w["end"]) / 2
            best = min(turns, key=lambda t: 0 if t[0] <= mid <= t[1] else min(abs(mid - t[0]), abs(mid - t[1])))[2]
        w["spk"] = best if best is not None else 0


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
    p.add_argument("dir", nargs="?")
    p.add_argument("--enroll", help="build your voiceprint from this recording of you talking alone, then exit")
    p.add_argument("--match-threshold", type=float, default=MATCH_THRESHOLD)
    p.add_argument("--model", choices=MODELS, default="full")
    p.add_argument("--language", default=None)
    p.add_argument("--mode", choices=("clean", "verbatim"), default="clean")
    p.add_argument("--threshold", type=float, default=SPK_THRESHOLD, help="speaker clustering threshold (lower = more speakers)")
    p.add_argument("--speakers", type=int, default=-1, help="force the number of speakers per track (default: detect)")
    args = p.parse_args()

    if not shutil.which("ffmpeg"):
        sys.exit("ffmpeg not found (brew install ffmpeg)")
    if args.enroll:
        log("STAGE: Learning your voice…")
        print(json.dumps(enroll(Path(args.enroll))))
        return
    if not args.dir:
        sys.exit("give a recording folder, or --enroll <file>")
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

        # Who is speaking: split every track by voice, then label the voices.
        turns_by_track = {}
        for name, audio in present.items():
            log(f"STAGE: Telling voices apart ({'what you heard' if name == 'system' else 'your microphone'})…")
            try:
                turns_by_track[name] = diarize(audio, args.threshold, args.speakers)
            except Exception as e:                      # never lose a transcript over diarization
                log(f"diarization failed on {name}: {e}")
                turns_by_track[name] = []
        if "mic" in words and "system" in words:
            words["mic"] = drop_bleed(words["mic"], words["system"])
        for name, ws in words.items():
            if turns_by_track.get(name):
                assign_speakers(ws, turns_by_track[name])
            else:
                for w in ws:
                    w["spk"] = 0

        # Labels. With a voice profile, every voice in either track that sounds like you is "You" (so you are
        # found even when the mic also hears other people); without one, the mic's most-talkative voice is "You".
        profile = load_profile()
        you: set[tuple[str, int]] = set()
        if profile is not None:
            for name, audio in present.items():
                if not turns_by_track.get(name):
                    if name == "mic":
                        you.add(("mic", 0))      # diarization unavailable: assume the mic is you
                    continue
                for sp in sorted({w["spk"] for w in words[name]}):
                    v = voice_of(audio, turns_by_track[name], sp)
                    if v is not None:
                        sim = float(v @ profile)
                        log(f"voice match {name}/{sp}: {sim:.2f}")
                        if sim >= args.match_threshold:
                            you.add((name, sp))
        elif "mic" in words:
            talk = {}
            for w in words["mic"]:
                talk[w["spk"]] = talk.get(w["spk"], 0.0) + (w["end"] - w["start"])
            if talk:
                you.add(("mic", max(talk, key=talk.get)))
        labels: dict[tuple[str, int], str] = {k: "You" for k in you}
        n = 0
        for name in ("system", "mic"):
            for sp in sorted({w["spk"] for w in words.get(name, [])}):
                if (name, sp) not in labels:
                    n += 1
                    labels[(name, sp)] = f"Speaker {n}"
        n_voices = len(labels)

        if len(words) == 1 and n_voices == 1:
            only = next(iter(words.values()))
            result["transcript"] = "\n\n".join(join(u["words"]) for u in utterances(only, "", gap=2.5))
        else:
            utts = []
            for name, ws in words.items():
                for sp in sorted({w["spk"] for w in ws}):
                    utts += utterances([w for w in ws if w["spk"] == sp], labels[(name, sp)])
            utts.sort(key=lambda u: u["start"])
            turns: list[dict] = []
            for u in utts:
                if turns and turns[-1]["speaker"] == u["speaker"]:
                    turns[-1]["words"] += u["words"]
                    turns[-1]["end"] = u["end"]
                else:
                    turns.append({"speaker": u["speaker"], "start": u["start"], "end": u["end"], "words": list(u["words"])})
            result["transcript"] = "\n\n".join(f"{t['speaker']}: {join(t['words'])}" for t in turns)
            result["turns"] = [{"speaker": t["speaker"], "start": round(t["start"], 2), "end": round(t["end"], 2),
                                "text": join(t["words"])} for t in turns]
        result["speakers"] = sorted(set(labels.values()), key=lambda l: (l != "You", l))

    (rec / "result.json").write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
    log("done")


if __name__ == "__main__":
    main()
