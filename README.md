# <img src="docs/images/icon.png" width="44" alt=""> DownEcho

[日本語](README.ja.md) · [Architecture](docs/architecture.md) · [Contributing](CONTRIBUTING.md)

DownEcho transcribes conversations from your microphone, Mac apps, or an audio file. It labels speakers and can display Japanese and English side by side. Speech recognition and translation run on your Mac.

![A sample conversation. Drafts become speaker turns, then the selected passage is highlighted during replay.](docs/images/demo-en.gif)

## Install

On an Apple silicon Mac running macOS 15 or later, download **DownEcho-macOS-arm64.zip** from [GitHub Releases](https://github.com/hoppiece/DownEcho/releases/latest). Unzip it and move **DownEcho.app** to Applications. The release is signed with Developer ID and notarized by Apple.

On first launch, choose **Download** to fetch the three speech models from Hugging Face (about 2.55 GB). Subsequent launches work offline.

## Usage

- **Speech recognition** — Choose **Settings → Transcription → Model** while stopped. Set the speech language in the same section. Use **Cohere 2** (default) for mixed Japanese and English. To try the Japanese-only beta, select **Haas-ja 1.5 β** and confirm the one-time download (about 1.30 GB).
- **Meetings and videos** — Choose an input in the sidebar, then press **Start** or `⌃⌥Space`. Choose a microphone and individual Mac apps in **Settings → Input**. Muting a call does not mute DownEcho’s microphone.
- **Recording and replay** — Enable **Save audio** before capture to save a mono WAV. Open the audio and exported SRT together with `⌘O` to replay a passage from its subtitle without running recognition again.
- **History** — After stopping, press `⌘S` to name and save a transcript. Open it under **History** in the sidebar to restore speaker names, timestamps and audio links. To add an older recording, open the WAV and SRT together with `⌘O`, then press `⌘S`.
- **Resume Recording** — Open a saved transcript and choose **Resume Recording**. Each take gets a new WAV and continues the document timeline. Press `⌘S` again to keep the changes, or `⌘N` to start a separate document.
- **Dictation** — In another app’s text field, double-tap the same `⌘` key to start or stop microphone dictation. This requires Accessibility access.

With a microphone and one playback source, DownEcho reduces speaker echo by default. **Settings → Microphone** also offers noise reduction. Both filters affect only the microphone signal used for transcription. Saved audio and the audio sent to a call are unchanged.

## Live translation

Enable **Translate** in the sidebar. On first use, review the [PLaMo Community License](https://plamo.preferredai.jp/info/plamo-community-license-en). The two models (about 2.38 GB total) download only after you agree. You can also download them from **Settings → Models and Licenses → PLaMo 3 Translate**. Commercial use is subject to PFN’s terms.

Translation starts off on every launch. Choose **Japanese ↔ English** or a fixed target language. Translations appear below the original by default. Choose **Settings → Original and translation → Side by side** for parallel columns. TXT, SRT, and dictation use the original text.

## Build from source

Install Xcode or Command Line Tools with Swift 6. The following builds the release configuration that downloads speech models at first launch.

```sh
git clone https://github.com/hoppiece/DownEcho.git
cd DownEcho
./build.sh distribution
open .build/DownEcho.app
```

During development, run `make install` from the repository to update the installed copy. Updating a signed app requires the corresponding signing identity. See [local builds](CONTRIBUTING.md#local-builds).

Run `./build.sh` to bundle speech models instead. Both variants download Haas and translation models separately. The script verifies SHA-256 digests against [Dependencies.lock](Dependencies.lock). Rebuilding with the default ad hoc signature can invalidate macOS permission grants. See [Contributing](CONTRIBUTING.md) for signing and tests.

## Permissions and privacy

macOS requests Microphone or System Audio Recording access according to your inputs. Transcripts only appear in your local history after you choose **Save to History**. The entry links to the original audio. Removing it leaves the audio and exported TXT or SRT files intact. Double-Command dictation never enters history. Dictation briefly uses the system clipboard. Check clipboard managers and folder sync settings when working with sensitive material.

## Models and licenses

| Component | Role | Quantization / Runtime | License |
| --- | --- | --- | --- |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) · [paper](https://arxiv.org/abs/2612.19230) | Speech recognition (2B) | `Q8_0` GGUF | Apache-2.0 |
| [Haas-ja-v1.5](https://huggingface.co/third-intelligence/Haas-ja-v1.5) · [Haas-ASR](https://github.com/third-intelligence/Haas-ASR/tree/main/ondevice/coreml) | Japanese ASR (beta) | [FP16 Core ML](https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML) | Apache-2.0 |
| [NVIDIA Nemotron 3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) · [paper](https://arxiv.org/abs/2611.12246) | Speaker diarization (≤ 8 speakers/track) | `BF16` GGUF | OpenMDW-1.1 |
| [Silero VAD v6.2](https://github.com/snakers4/silero-vad/tree/v6.2) | Frame-level VAD (32 ms) | `F32` GGUF | MIT |
| [PLaMo 3 Translate 0.8B](https://huggingface.co/pfnet/plamo-3-translate-0.8b-GGUF) / [2B](https://huggingface.co/pfnet/plamo-3-translate-2b-GGUF) | Draft / final translation | `Q4_K_M` GGUF | [PLaMo Community License](https://plamo.preferredai.jp/info/plamo-community-license-en) |
| [SpeexDSP 1.2.1](https://github.com/xiph/speexdsp/tree/SpeexDSP-1.2.1) · [Valin, 2007](https://arxiv.org/abs/1602.08044) | Echo cancellation and noise suppression | Static library | [BSD](https://github.com/xiph/speexdsp/blob/SpeexDSP-1.2.1/COPYING) |
| [transcribe.cpp v0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) & `ggml` | Speech Metal / CPU inference | `CTranscribe.framework` | MIT |
| [llama.cpp b13360](https://github.com/ggml-org/llama.cpp/releases/tag/b13360) | Translation XPC service | `llama.framework` | MIT |

DownEcho is licensed under [Apache-2.0](LICENSE). See [Resources/Licenses/Models.txt](Resources/Licenses/Models.txt) and [NOTICE](NOTICE) for GGUF conversions and bundled third-party notices, and [docs/architecture.md](docs/architecture.md) for pipeline design.

Built with PLaMo
