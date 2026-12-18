# <img src="docs/images/icon.png" width="44" alt=""> DownEcho

[日本語](README.ja.md) · [How it works](docs/architecture.md) · [Contributing](CONTRIBUTING.md)

DownEcho transcribes microphone input, Mac audio and audio files on Apple silicon. It runs speech recognition and speaker diarization locally. The interface is available in English and Japanese.

![A sample conversation. Drafts become speaker turns, then the selected passage is highlighted during replay.](docs/images/demo-en.gif)

## Build

Requires macOS 15 or later and Xcode or Command Line Tools with Swift 6. From the repository root, run

```sh
./build.sh
open .build/DownEcho.app
```

The first build downloads the runtime and about 2.4 GiB of model weights. The script checks [pinned SHA-256 hashes](Dependencies.lock). The app can then run offline.

## Use

- **Live audio** — Choose a source and press **Start** or ⌃⌥Space. Switch sources during capture. For individual apps, choose **Audio source** and click **Done**. Muting a call leaves DownEcho’s microphone active.
- **Dictation** — Focus a text field in another app. Tap the same ⌘ key twice to start and twice to stop. This uses only the microphone and needs Accessibility access. Text passes through the clipboard.
- **Files and replay** — Open audio with ⌘O. For live sessions, enable **Save audio** before starting if you want a WAV. Click a speaker name to rename it or a play button to hear the passage.
- **Export** — Save text or SRT subtitles before quitting. For synced replay, open the audio and its SRT together. With multiple recordings, use **Save Subtitles for This Audio** for each one.

macOS requests microphone and system audio access as needed. DownEcho does not upload audio or transcripts. Check the settings of clipboard managers and synced folders before handling sensitive material.

## Models and licenses

| Component | Role | License |
| --- | --- | --- |
| [Silero VAD v6.2](https://github.com/snakers4/silero-vad/tree/v6.2) | Speech detection | MIT |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) · [paper](https://arxiv.org/abs/2612.19230) | Speech recognition, 2B Q8_0 | Apache-2.0 |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) · [paper](https://arxiv.org/abs/2611.12246) | Speaker activity, BF16 | OpenMDW-1.1 |
| [transcribe.cpp v0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) and ggml | Inference | MIT |

DownEcho is licensed under [Apache-2.0](LICENSE). See [third-party notices](Resources/Licenses/Models.txt) for the GGUF conversions and bundled dependencies.
