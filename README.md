# <img src="docs/images/icon.png" width="44" alt=""> DownEcho

[日本語](README.ja.md) · [Architecture](docs/architecture.md) · [Contributing](CONTRIBUTING.md)

A macOS application for local speech recognition and speaker diarization of microphone input, Mac audio, and audio files on Apple silicon.

All inference runs on-device via `transcribe.cpp` (`ggml`), combining **Cohere Transcribe 2** (2B `Q8_0`), **NVIDIA Nemotron 3 Diarization** (`BF16`), and **Silero VAD v6.2** (`F32`) in a single native binary—no cloud API, Python runtime, or virtual audio driver. Audio and transcripts stay on the Mac.

![A sample conversation. Drafts become speaker turns, then the selected passage is highlighted during replay.](docs/images/demo-en.gif)

## Install

On an Apple silicon Mac running macOS 15 or later, download **DownEcho-macOS-arm64.zip** from [GitHub Releases](https://github.com/hoppiece/DownEcho/releases/latest). Unzip it and move **DownEcho.app** to Applications.

On first launch, choose **Download** to fetch three models from Hugging Face (2.55 GB total). DownEcho checks their sizes and SHA-256 digests and stores them in `~/Library/Application Support/DownEcho/Models/`. Subsequent launches work offline.

## Capabilities

- **Local ASR + diarization**: Runs Cohere Transcribe 2 (Japanese / English, automatic or fixed language, verbatim or clean style) alongside Nemotron 3 Diarization (up to 8 speakers per track and session). Provisional drafts update live, then resolve into speaker-attributed turns.
- **Audio capture without virtual drivers**: Captures microphone input (`AVAudioEngine`) and either the Mac system mix or individual apps via Core Audio process taps (`AudioHardwareCreateProcessTap` — audio-only, no screen frames, no output volume or routing changes). Live sources can be switched on a single recording timeline.
- **File transcription & synchronized replay**: Open audio files (`⌘O`) for offline processing, or enable **Save audio** before a live session to write a 16 kHz mono WAV. Replay supports 0.5×–2× speed, cue looping, speaker renaming, and TXT / SRT export. Reopening an audio file with its SRT restores synchronized replay without re-running inference.
- **Double-⌘ dictation**: Double-tap the same `⌘` key in another app's text field to dictate from the microphone. Requires Accessibility access and pastes via a temporary pasteboard lease that restores prior contents.
- **Bilingual UI**: English and Japanese interface, configured independently of the speech recognition language.

## Build from source

Requires Apple silicon, macOS 15 or later, and Xcode or Command Line Tools with Swift 6.

```sh
./build.sh
open .build/DownEcho.app
```

The first build downloads `TranscribeCpp.xcframework` (`v0.6.0`) and ~2.4 GiB of GGUF weights, verifies their [pinned SHA-256 digests](Dependencies.lock), and embeds them into `DownEcho.app/Contents/Resources/Models/`. Once built, the app runs completely offline.

Builds are ad hoc signed by default; set `DOWNECHO_SIGN_IDENTITY` to keep macOS permission grants across rebuilds (see [CONTRIBUTING.md](CONTRIBUTING.md)).

## Usage notes

- **Shortcuts**: `⌃⌥Space` starts/stops in-app transcription. Double-tapping left or right `⌘` starts/stops mic-only dictation in another app.
- **Permissions**: macOS prompts for Microphone and System Audio Recording as needed; Accessibility is only required for double-⌘ dictation. Muting inside a call app does not mute DownEcho's microphone.
- **Local storage & privacy**: Audio and transcripts are never transmitted. Saved WAV, TXT, and SRT files are written locally with owner-only permissions (`0600`) via atomic rename; transcripts are not persisted automatically on quit. Note that DownEcho is not sandboxed (required for Core Audio process taps and Accessibility dictation), and dictation briefly uses the system pasteboard tagged `TransientType` / `ConcealedType`—review synced folder and clipboard manager settings when handling sensitive material.

## Models and licenses

| Component | Role | Quantization / Runtime | License |
| --- | --- | --- | --- |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) · [paper](https://arxiv.org/abs/2612.19230) | Speech recognition (2B) | `Q8_0` GGUF | Apache-2.0 |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) · [paper](https://arxiv.org/abs/2611.12246) | Speaker diarization (≤ 8 speakers/track) | `BF16` GGUF | OpenMDW-1.1 |
| [Silero VAD v6.2](https://github.com/snakers4/silero-vad/tree/v6.2) | Frame-level VAD (32 ms) | `F32` GGUF | MIT |
| [transcribe.cpp v0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) & `ggml` | Metal / CPU inference | `CTranscribe.framework` | MIT |

DownEcho is licensed under [Apache-2.0](LICENSE). See [Resources/Licenses/Models.txt](Resources/Licenses/Models.txt) for GGUF conversions and bundled third-party notices, and [docs/architecture.md](docs/architecture.md) for pipeline internals.
