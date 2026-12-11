# ScribeIt

Local transcription with Cohere's open-weight **Transcribe 2** models. Nothing leaves your Mac.

- `scribeit.py` – command-line tool: any audio/video file or URL → txt / srt / vtt / json.
- `app/` – macOS menu bar app: global hotkey, records system audio (meeting participants) + your mic,
  transcribes with word timestamps, writes a title and summary with Apple's on-device model, copies the
  transcript to the clipboard, and keeps a scrollable library.

## CLI

Requires [`uv`](https://docs.astral.sh/uv/) and `ffmpeg`.

```bash
./scribeit.py meeting.mp4                  # clean text to stdout
./scribeit.py talk.mp3 -f srt -o out/      # subtitles with word-level timing
./scribeit.py clip.wav -m verbatim -l en   # keep fillers, fix the language
./scribeit.py clip.wav --nano              # 450M model: faster, a bit less accurate
```

## Menu bar app (macOS 26, Apple silicon)

```bash
app/build.sh && cp -R app/build/ScribeIt.app ~/Applications/
```

- **⌃⌥⌘T** start/stop recording, **⌃⌥⌘L** open the library.
- Grant Microphone and Screen & System Audio Recording when asked.
- Titles/summaries need Apple Intelligence enabled; otherwise the first line of the transcript is used.
- Data lives in `~/Documents/ScribeIt` (`config.json` sets model, language, verbatim mode, keep-audio).
- Audio is deleted after a successful transcription unless `keepAudio` is true.

Only record calls where everyone has agreed to it; consent laws vary.

## Speakers

- Voices on both tracks are separated locally (sherpa-onnx; small open models downloaded on first use to `~/Documents/ScribeIt/models`).
- **My voice…** (menu bar, or the library header) records you reading a passage and saves a voiceprint to
  `~/Documents/ScribeIt/voices/me.json`. Any voice that matches it is labelled "You", even when other people
  are on your mic. Other voices become "Speaker N".
- Voiceprints never leave your Mac; use "Delete my voice" to remove yours.

