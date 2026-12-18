# From audio to speaker turns

[DownEcho](../README.md) · [日本語](architecture.ja.md)

```text
Microphone ─┐
App taps ───┼─► 16 kHz mono per source ─┬─► Silero VAD ─► Cohere ASR ──┐
Audio file ─┘                           │                             ├─► timed text
                                        └─► Nemotron speaker turns ───┘
```

## One timeline, separate inputs

[Core Audio taps](../Sources/Capture.swift) capture the Mac mix or individual apps. A browser’s tabs can share a process. Each source gets its own resampler, speech detector and speaker state. Two people on the same call share a track. Speaker numbers are local to a track and session.

On a source change, DownEcho opens the new devices before committing the switch. A gate orders the last old buffer, the change and the first new buffer on the [signal queue](../Sources/Pipeline.swift). Removed tracks flush pending speech. Retained tracks keep their context. The optional [WAV writer](../Sources/Recording.swift) mixes samples on the same clock, before silence is removed.

## A draft can change its mind

[Silero VAD](https://github.com/snakers4/silero-vad/tree/v6.2) supplies speech probabilities in 32 ms frames. The [segmenter](../Sources/Engine.swift) emits growing windows. [Cohere Transcribe 2](https://arxiv.org/abs/2612.19230) decodes each window again. Only the latest queued draft per track is useful, and finals take priority.

A longer final can still omit a sentence. DownEcho looks for text that persisted across drafts and disappeared from the final. Strong evidence triggers a bounded retry with different audio boundaries. Drafts guide the retry. Only a final decode enters the export. Short clips can also confuse language detection, so automatic mode gives nearby short playback utterances time to join.

## Assigning words to speakers

A streaming diarizer has memory. Feeding it every growing window would count the same sound repeatedly. The [live path](../Sources/Speakers.swift) advances [Nemotron 3 Diarization](https://arxiv.org/abs/2611.12246) only through samples safe from a later cut. Files use a continuous stream including pauses.

For a region with multiple speakers, DownEcho aligns word times with activity intervals. A Viterbi pass balances disagreement duration against a cost for switching speakers. Switching at punctuation costs less than switching inside a word. This reduces fragmented captions and can absorb a real short interjection. Simultaneous voices can share a label. A single mixed track can still lose words from either speaker.

[On screen](../Sources/TranscriptLayout.swift), adjacent cues from the same speaker form a paragraph. The original cues still drive replay and SRT export.
