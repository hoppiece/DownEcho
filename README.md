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

In **Settings → Microphone**, echo cancellation is on by default when using a mic and one playback source. Noise reduction is optional. Both settings affect recognition only. Saved WAV files retain the original audio.

## Live translation (experimental)

Turn on **Translate (Beta)** in the sidebar. Translations appear below the original by default. For parallel columns, choose **Settings → Original and translation → Side by side**. Choose automatic switching between Japanese and English or a fixed output language. PLaMo 3 Translate 0.8B produces drafts and 2B translates the final cues. For a fixed target, speech identified as already in that language keeps its original wording. An English sentence split across two consecutive cues by the same speaker may receive a single translation. TXT, SRT and dictation into other apps retain the source text.

Translation starts off. The first time you enable it, or under **Settings → Translation Models**, review the [PLaMo Community License](https://plamo.preferredai.jp/info/plamo-community-license-en). The two models (2.38 GB total) download only after you agree. Check PFN’s terms for commercial use.

## Build from source

Use an Apple silicon Mac running macOS 15 or later with Xcode or Command Line Tools including Swift 6. To build the first-launch download variant used for releases, run

```sh
git clone https://github.com/hoppiece/DownEcho.git
cd DownEcho
./build.sh distribution
open .build/DownEcho.app
```

To bundle the ASR, diarization and VAD weights, replace the build command with `./build.sh`. Translation weights are separate in both variants. The build verifies the SHA-256 digests in [Dependencies.lock](Dependencies.lock) and signs locally with an ad hoc identity by default. See [Contributing](CONTRIBUTING.md) for tests and local signing.

## Usage notes

- **Shortcuts**: `⌃⌥Space` starts/stops in-app transcription. Double-tapping left or right `⌘` starts/stops mic-only dictation in another app.
- **Permissions**: macOS prompts for Microphone and System Audio Recording as needed; Accessibility is only required for double-⌘ dictation. Muting inside a call app does not mute DownEcho's microphone.
- **Local storage & privacy**: Audio and transcripts are never transmitted. Saved WAV, TXT, and SRT files are written locally with owner-only permissions (`0600`) via atomic rename; transcripts are not persisted automatically on quit. Note that DownEcho is not sandboxed (required for Core Audio process taps and Accessibility dictation), and dictation briefly uses the system pasteboard tagged `TransientType` / `ConcealedType`—review synced folder and clipboard manager settings when handling sensitive material.

## Models and licenses

| Component | Role | Quantization / Runtime | License |
| --- | --- | --- | --- |
| [PLaMo 3 Translate 0.8B](https://huggingface.co/pfnet/plamo-3-translate-0.8b-GGUF) / [2B](https://huggingface.co/pfnet/plamo-3-translate-2b-GGUF) | Draft / final translation | `Q4_K_M` GGUF | [PLaMo Community License](https://plamo.preferredai.jp/info/plamo-community-license-en) |
| [llama.cpp b13360](https://github.com/ggml-org/llama.cpp/releases/tag/b13360) | Translation XPC service | `llama.framework` | MIT |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) · [paper](https://arxiv.org/abs/2612.19230) | Speech recognition (2B) | `Q8_0` GGUF | Apache-2.0 |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) · [paper](https://arxiv.org/abs/2611.12246) | Speaker diarization (≤ 8 speakers/track) | `BF16` GGUF | OpenMDW-1.1 |
| [SpeexDSP 1.2.1](https://github.com/xiph/speexdsp/tree/SpeexDSP-1.2.1) · [Valin, 2007](https://arxiv.org/abs/1602.08044) | Echo cancellation and noise suppression | Static library | [BSD](https://github.com/xiph/speexdsp/blob/SpeexDSP-1.2.1/COPYING) |
| [Silero VAD v6.2](https://github.com/snakers4/silero-vad/tree/v6.2) | Frame-level VAD (32 ms) | `F32` GGUF | MIT |
| [transcribe.cpp v0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) & `ggml` | Metal / CPU inference | `CTranscribe.framework` | MIT |

DownEcho is licensed under [Apache-2.0](LICENSE). See [Resources/Licenses/Models.txt](Resources/Licenses/Models.txt) for GGUF conversions and bundled third-party notices, and [docs/architecture.md](docs/architecture.md) for pipeline internals.

Built with PLaMo
