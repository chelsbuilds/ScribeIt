#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "transformers[torch,audio] @ git+https://github.com/huggingface/transformers",
#   "torch",
#   "soundfile",
#   "librosa",
# ]
# ///
"""Transcribe any audio/video file or URL with Cohere's open-weight Transcribe 2 models.

Examples:
  ./transcribe.py meeting.mp4
  ./transcribe.py talk.mp3 podcast.m4a -f srt          # subtitles, word-timed
  ./transcribe.py https://youtu.be/xyz -l en -m clean  # needs yt-dlp
  ./transcribe.py clip.wav --nano -f json -o out/
"""
from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

MODELS = {
    "full": "CohereLabs/cohere-transcribe-2.0",       # 2B, most accurate
    "nano": "CohereLabs/cohere-transcribe-2.0-nano",  # 450M, faster
}
LANGS = "ar de el en es fr it ja ko nl pl pt vi zh".split()
FORMATS = ("txt", "srt", "vtt", "json")


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def is_url(s: str) -> bool:
    return s.startswith(("http://", "https://"))


def fetch_url(url: str, workdir: Path) -> Path:
    """Download a URL's audio with yt-dlp (handles YouTube, podcasts, direct links...)."""
    cmd = shutil.which("yt-dlp")
    argv = [cmd] if cmd else (["uvx", "yt-dlp"] if shutil.which("uvx") else None)
    if argv is None:
        sys.exit("URL input needs yt-dlp (brew install yt-dlp, or install uv for uvx).")
    log(f"Downloading {url} ...")
    subprocess.run(
        argv + ["-x", "--audio-format", "wav", "-o", str(workdir / "dl.%(ext)s"), url],
        check=True, stdout=sys.stderr,
    )
    return next(workdir.glob("dl.*"))


def to_wav(src: Path, workdir: Path) -> Path:
    """Decode anything ffmpeg understands (audio or video) to 16 kHz mono WAV."""
    if not shutil.which("ffmpeg"):
        sys.exit("ffmpeg is required (brew install ffmpeg).")
    out = workdir / "audio16k.wav"
    r = subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error", "-i", str(src), "-vn", "-ac", "1", "-ar", "16000", str(out)],
        capture_output=True, text=True,
    )
    if r.returncode != 0 or not out.exists():
        sys.exit(f"ffmpeg could not read {src}: {r.stderr.strip()}")
    return out


def ts(t: float, sep: str) -> str:
    ms = round(t * 1000)
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02}:{m:02}:{s:02}{sep}{ms:03}"


def segment(words: list[dict], max_chars=84, max_dur=6.0, gap=0.8) -> list[dict]:
    """Group word timings into subtitle-sized cues."""
    cues, cur = [], []
    for w in words:
        start, end = w["timestamp"]
        if cur:
            text_len = sum(len(x["text"]) + 1 for x in cur)
            prev_end = cur[-1]["timestamp"][1]
            ends_sentence = cur[-1]["text"].rstrip().endswith((".", "?", "!", "。", "？", "！"))
            if (start - prev_end > gap or start - cur[0]["timestamp"][0] > max_dur
                    or text_len + len(w["text"]) > max_chars or (ends_sentence and text_len > 25)):
                cues.append(cur)
                cur = []
        cur.append(w)
    if cur:
        cues.append(cur)
    joiner = "" if words and any(ord(c) > 0x2E80 for c in words[0]["text"]) else " "  # zh/ja: no spaces
    return [
        {"start": c[0]["timestamp"][0], "end": c[-1]["timestamp"][1], "text": joiner.join(x["text"] for x in c)}
        for c in cues
    ]


def render(fmt: str, text: str, words: list[dict] | None, meta: dict) -> str:
    if fmt == "txt":
        return text + "\n"
    if fmt == "json":
        return json.dumps({**meta, "text": text, "words": words}, ensure_ascii=False, indent=2) + "\n"
    cues = segment(words or [])
    if fmt == "srt":
        return "\n".join(f"{i}\n{ts(c['start'], ',')} --> {ts(c['end'], ',')}\n{c['text']}\n"
                         for i, c in enumerate(cues, 1))
    return "WEBVTT\n\n" + "\n".join(f"{ts(c['start'], '.')} --> {ts(c['end'], '.')}\n{c['text']}\n" for c in cues)


def pick_device(requested: str | None) -> str:
    import torch
    if requested:
        return requested
    if torch.cuda.is_available():
        return "cuda"
    if torch.backends.mps.is_available():
        return "mps"
    return "cpu"


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("inputs", nargs="+", help="audio/video files or URLs")
    p.add_argument("-f", "--format", choices=FORMATS, default="txt", help="output format (srt/vtt/json include word timing)")
    p.add_argument("-o", "--outdir", help="write <name>.<fmt> here instead of printing to stdout")
    p.add_argument("-l", "--language", choices=LANGS, help="spoken language (default: auto-detect)")
    p.add_argument("-m", "--mode", choices=("verbatim", "clean"), default="clean",
                   help="clean drops fillers/repeats (default); verbatim keeps 'uh', stutters")
    p.add_argument("--nano", action="store_true", help="use the 450M Nano model (faster, a bit less accurate)")
    p.add_argument("--device", choices=("cuda", "mps", "cpu"), help="default: best available")
    args = p.parse_args()

    need_ts = args.format != "txt"

    import torch
    from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor

    model_id = MODELS["nano" if args.nano else "full"]
    device = pick_device(args.device)
    log(f"Loading {model_id} on {device} (first run downloads the weights) ...")
    processor = AutoProcessor.from_pretrained(model_id)
    model = AutoModelForSpeechSeq2Seq.from_pretrained(model_id).to(device).eval()

    outdir = Path(args.outdir) if args.outdir else None
    if outdir:
        outdir.mkdir(parents=True, exist_ok=True)

    for item in args.inputs:
        with tempfile.TemporaryDirectory() as td:
            work = Path(td)
            src = fetch_url(item, work) if is_url(item) else Path(item).expanduser()
            if not src.exists():
                log(f"skip: {item} not found")
                continue
            name = "download" if is_url(item) else src.stem
            log(f"Transcribing {item} ...")
            wav = to_wav(src, work)

            inputs = processor.apply_transcription_request(
                str(wav), language=args.language, transcript_mode=args.mode
            ).to(device, dtype=model.dtype)
            with torch.inference_mode():
                out = model.generate(**inputs, return_alignment_logits=need_ts)

            words = None
            if need_ts:
                text = processor.decode(out.sequences, skip_special_tokens=True)
                aligned = processor.align_word_timestamps(
                    text, out.alignment_logits, inputs["attention_mask"],
                    language=args.language, audio_chunk_index=inputs["audio_chunk_index"],
                )
                words = [{"text": w["text"], "timestamp": list(w["timestamp"])} for w in aligned[0]["chunks"]]
                text = text[0]
            else:
                text = processor.decode(out, skip_special_tokens=True, audio_chunk_index=inputs["audio_chunk_index"])[0]

            result = render(args.format, text, words, {"source": item, "model": model_id, "mode": args.mode})
            if outdir:
                dest = outdir / f"{name}.{args.format}"
                dest.write_text(result, encoding="utf-8")
                log(f"  -> {dest}")
            else:
                if len(args.inputs) > 1:
                    print(f"\n=== {item} ===")
                print(result, end="")


if __name__ == "__main__":
    main()
