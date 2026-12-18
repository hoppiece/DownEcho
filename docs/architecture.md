# DownEcho Architecture

[DownEcho](../README.md) · [日本語](architecture.ja.md)

This report describes the internal architecture of DownEcho: how it captures audio on macOS without virtual drivers, coordinates multi-source timelines, couples windowed ASR (**Cohere Transcribe 2**) with streaming and offline speaker diarization (**NVIDIA Nemotron 3 Diarization**), recovers from windowed ASR omissions, and maintains responsive UI updates and synchronized replay.

---

## 1. System Overview & Model Stack

DownEcho is a native Swift / AppKit / SwiftUI macOS 15+ (`arm64`) application linked directly against `CTranscribe.framework` (`transcribe.cpp` v0.6.0 + `ggml`). All three neural models are verified by SHA-256 against [`Dependencies.lock`](../Dependencies.lock) during `./build.sh` and bundled under `DownEcho.app/Contents/Resources/Models/`. The compiled binary contains no network client code.

```text
  Audio Inputs (Callback Threads)         Signal Queue (local.downecho.vad)             Inference Queue (local.downecho.decode)
  ┌──────────────────────────┐           ┌──────────────────────────────────────┐      ┌────────────────────────────────────────────┐
  │ AVAudioEngine (Mic)      │──┐        │ Per-track Resampler (16 kHz mono)    │      │ Nemotron 3 Diarization (BF16, 4 threads)   │
  │ CATap + Agg. Dev (Apps)  │──┼─Gate──►│  ├─► Recording (4096-blk WAV mixer)  │      │  ├─ Live: monotonic Prefix (LOW_LATENCY)   │
  │ AVAudioFile (Offline)    │──┘        │  ├─► File raw audio (offline mode) ──┼─────►│  └─ File: continuous (VERY_HIGH_LATENCY)   │
  └──────────────────────────┘           │  └─► Silero VAD v6.2 (32 ms, CPU)    │      │                                            │
                                         │       └─► Segmenter (Phrase emit) ───┼─────►│ Cohere Transcribe 2 (2B Q8_0, Metal/Auto)  │
                                         └──────────────────────────────────────┘      │  ├─ Truncation / repetition bisect         │
                                                                                       │  ├─ PhraseReview omission recovery         │
                                              Main Queue (Studio / SwiftUI)            │  └─ Optional JA timing refinement pass     │
                                         ┌──────────────────────────────────────┐      │                                            │
                                         │ DraftRows + TranscriptIndex/Layout   │◄─────┤ SpeakerAlignment (overlap + Viterbi DP)    │
                                         │ InputLevels / SessionStats / Replay  │      └────────────────────────────────────────────┘
                                         │ DictationHUD + PasteQueue            │
                                         └──────────────────────────────────────┘
```

| Model | Artifact (`Resources/Models/`) | Backend & Threading | Session Scope | Role |
| --- | --- | --- | --- | --- |
| Silero VAD v6.2 | `silero-vad-v6.2-F32.gguf` | `TRANSCRIBE_BACKEND_CPU`, `n_threads = 1` | 1 recurrent state per active `Track` | 512-sample (32 ms) speech probabilities |
| Cohere Transcribe 2 (2B) | `cohere-transcribe-2.0-Q8_0.gguf` | `TRANSCRIBE_BACKEND_AUTO` (Metal on Apple silicon) | 1 `Decoder` retained across sessions | Windowed ASR (`VERBATIM` / `CLEAN`), optional word timestamps |
| NVIDIA Nemotron 3 Diarization | `Nemotron-3-Diarization-BF16.gguf` | `TRANSCRIBE_BACKEND_AUTO`, `n_threads = 4` | 1 model per `Pipeline`, 1 stream per `Track` | Speaker activity intervals (up to 8 speakers per track) |

`transcribe_init_backends_default()` runs once at process initialization ([`Engine.swift`](../Sources/Engine.swift)). The shared `Decoder` is warmed up asynchronously on launch and explicitly released via `transcribe_close` during `Studio.shutdown()` before process exit so Metal buffers are torn down while the GPU device is still alive.

---

## 2. Concurrency, Scheduling & Backpressure

Each stage owns its mutable state strictly on a single serial queue ([`Pipeline.swift`](../Sources/Pipeline.swift), [`Studio.swift`](../Sources/Studio.swift)):

| Queue / Context | Owns | Constraints |
| --- | --- | --- |
| Core Audio IO (`local.downecho.coreaudio`) / `AVAudioEngine` tap | Immediate `memcpy` of `AudioBufferList` into an owned `AVAudioPCMBuffer` (`ownedBuffer`) and `systemUptime` stamp | No resampling, model calls, or disk I/O |
| `Inputs.Gate` (`NSLock`) | Active `[Track: UUID]` endpoint map | Lock body only checks active ID or enqueues a switch boundary onto `signal` |
| `local.downecho.vad` (`signal`, `.userInitiated`) | Per-track `Resampler`, `Segmenter` (`Silero`), discontinuity state, RMS meters, `Recording` WAV writer | Must stay well ahead of real-time callbacks |
| `local.downecho.decode` (`inference`, `.userInitiated`) | `Nemotron` streams, `PhraseReview` map, `Decoder.recognize`, `SpeakerAlignment`, offline `filePhrases` buffer | Single writer to GPU/ggml sessions |
| `local.downecho.load` (`loader`, `.userInitiated`) | Shared `Decoder` lifetime, async `Pipeline` creation, SRT restoration | Never synchronously blocks on the main queue |
| Main queue | `Studio`, `Inputs` device lifetimes, `DictationTarget` / `PasteQueue`, SwiftUI / AppKit views | Receives coalesced `Event` callbacks asynchronously |

### Priority & Backpressure Policy

1. **Draft coalescing**: Live previews are stored in `drafts: [Track: Phrase]` under `backlog` lock—at most one queued preview per track. Only the transition from `nil` to non-`nil` enqueues a work item on `inference`. When dequeued, previews are discarded immediately if `pendingFinals > 0`. Even *after* Nemotron advances on a preview, `Pipeline.process` re-checks `pendingFinals > 0 || drafts[track] != nil` before running ASR so the incremental diarizer prefix is preserved while stale ASR work is skipped.
2. **Bounded final queue**: Finalized phrases (and raw audio chunks in offline file mode) acquire a `DispatchSemaphore` (`capacity = 16` for files, `max(12, tracks.count * 3)` for live). File mode blocks via `capacity.wait()` to bound memory even across long silences. Live mode uses non-blocking `capacity.wait(timeout: .now())`; on overflow, capture fails fast with an explicit message rather than silently dropping speech or growing unbounded buffers.
3. **Per-phrase option consistency (`RecognitionPolicy`)**: Users can toggle language, clean style, or diarization while a session is running. `RecognitionPolicy.resolve` pins the options captured on a phrase's first preview (keyed by `phrase.id`) through its final decode so Nemotron's incremental prefix and ASR settings stay consistent.
4. **Deterministic teardown**: On abort or app exit (`Studio.shutdown`), devices stop first (`inputs.stop()`), then `Pipeline.discard()` drains `signal.sync` followed by `inference.sync`, and finally `loader.sync` closes `Decoder`.

---

## 3. Audio Capture, Live Source Switching & Timeline Recording

### Capture Backends ([`Capture.swift`](../Sources/Capture.swift))

- **Microphone**: Uses `AVAudioEngine` with a 1024-frame input bus tap. Device selection is persisted by Core Audio UID (`kAudioOutputUnitProperty_CurrentDevice`) rather than volatile `AudioObjectID`. `MicrophoneMonitor` listens to `kAudioHardwarePropertyDevices` for hotplug updates, and `.AVAudioEngineConfigurationChange` stops capture cleanly if the active device changes unexpectedly.
- **Mac & Per-App Audio**: Uses macOS Core Audio process taps (`AudioHardwareCreateProcessTap` with `CATapDescription`) mounted into a private aggregate device (`kAudioAggregateDeviceIsPrivateKey = true`, `kAudioSubTapDriftCompensationKey = true`, `muteBehavior = .unmuted`). This path is audio-only: it requires no screen capture frames, installs no virtual audio driver, and leaves user output volume and routing untouched.
- **Process grouping**: `PlaybackApp.discover()` resolves each Core Audio process's enclosing `.app` bundle—including nested Chromium/Electron `.helper` processes via bundle path walking or `NSWorkspace.urlForApplication(withBundleIdentifier:)`—so multi-process applications map to a single selectable track. Browser tabs that share a single audio process cannot be separated by Core Audio.

### Atomic Live Source Switching

`Inputs.replace` and `Pipeline.prepareSwitch` allow switching microphones, system mix, or target apps during an active live session without breaking the timeline or WAV recording:

1. Retained tracks with unchanged endpoints remain open.
2. New devices are opened first, and new `Segmenter` instances (loading Silero VAD states) are staged off the lock. If any device or model initialization fails, newly opened devices are closed and the prior capture continues uninterrupted.
3. `gate.swap(nextIDs, commit: commit)` acquires `Gate`'s lock solely to enqueue the `signal.async` switch boundary (flushing removed tracks and installing staged tracks) and atomically swap active endpoint UUIDs. Late callbacks from retired devices are dropped by `gate.deliver`, guaranteeing strict ordering: `[last old buffer] → [track flush & swap] → [first new buffer]`.
4. Removed devices are closed outside the lock.

### Clocking, Discontinuities & Shared WAV Mixing ([`Pipeline.swift`](../Sources/Pipeline.swift), [`Recording.swift`](../Sources/Recording.swift))

- Each track owns an independent `Resampler` (`AVAudioConverter`, high-quality downmix to 16 kHz mono Float32).
- `Pipeline.feed` maintains a contiguous 16 kHz sample clock (`lastEnd[track]`) so callback timing jitter does not introduce artificial gaps. If wall uptime jumps by `> 0.45 s` (e.g., device suspension), `Segmenter.feed` flushes the in-flight utterance and resets `origin`.
- Some playback devices cease invoking IO callbacks entirely when playback pauses. A 0.25 s timer calls `checkForPause`, flushing any track silent for `> 0.95 s` of callback uptime so pending utterances finalize promptly.
- Optional **Recording** runs on the `signal` queue prior to VAD silence removal. Resampled tracks are summed into 4096-sample (~256 ms) blocks indexed on the shared 16 kHz clock. A 2-second lookback window (`32,000` samples) stays in memory to absorb interleaved callback timing across mic and system taps before clipping to `[-1, 1]` and writing 16-bit PCM WAV (`0600` permissions via `O_EXCL | O_NOFOLLOW | O_CLOEXEC`). If inter-input skew exceeds the already-flushed position (`start < written`), recording stops with an error while preserving partial audio.

---

## 4. VAD Endpointing & Windowed ASR Recovery

### Silero VAD Endpointing ([`Engine.swift`](../Sources/Engine.swift))

Each track runs an independent Silero VAD v6.2 stream on 512-sample (32 ms) frames with dual-threshold hysteresis and adaptive pause lengths:

| Parameter | Value (frames @ 32 ms) | Duration | Purpose |
| --- | --- | --- | --- |
| `onset` / `continuation` | `p >= 0.47` / `p >= 0.31` | — | Hysteresis to reject transient noise without clipping speech tails |
| `preRoll` / `nextPreRoll` | `9` / `8` | 288 ms / 256 ms | Preserves low-energy leading consonants before VAD onset |
| `trailing` | `6` | 192 ms | Trailing silence kept after pause triggers |
| `minimumVoiced` / `minimumAtStop` | `4` / `3` | 128 ms / 96 ms | Drops sub-128 ms clicks; allows shorter final word on manual stop |
| `pauseFrames` (mic / playback) | `19` / `24` | 608 ms / 768 ms | Standard end-of-utterance pause |
| `pauseFrames` (`joinShort`) | `38` (while voiced `< 125`) | 1.216 s (`< 4.0 s`) | Active on non-mic tracks in `auto` language mode; avoids mis-detecting language on short clips |
| `pauseFrames` (long buffer) | `9` (once buffered `>= 260`) | 288 ms (`>= 8.32 s`) | Tightens endpointing as buffer approaches the hard limit |
| `limitFrames` / `trimFrames` | `456` / `86` | 14.592 s / 2.752 s | Hard cap; cuts at lowest-energy 32 ms frame in the last 2.752 s and carries the unconsumed tail forward |
| `firstDraft` (preview cadence) | `40` | 1.28 s | Live growing-window preview emission interval (`voiced >= 4`, `quiet < 6`) |

### Windowed ASR & Truncation/Repetition Recovery

Cohere Transcribe 2 is decoded per window (`transcribe_run`). Word-level timestamps (`TRANSCRIBE_TIMESTAMPS_WORD`) are enabled only when Nemotron reports more than one speaker in the phrase, avoiding alignment overhead on single-speaker speech.

On final phrases (`>= 38,400` samples / 2.4 s), `Decoder.decode` treats `TRANSCRIBE_ERR_OUTPUT_TRUNCATED`, `TRANSCRIBE_ERR_OUTPUT_REPETITION`, `transcribe_was_truncated`, or a detected cyclic loop (`Recognition.repeating`: period 2–32 chars repeating `>= max(40, 5 × period)` chars) as incomplete. It recursively bisects the PCM at the lowest-energy 20 ms window (`quietCut`, 320-sample stride) up to `splitsLeft = 2` levels (at most 7 decode calls) and shifts word timestamps by `cut / 16` ms on join. Previews run with `splitsLeft = 0` so recovery never contends with finals.

### Draft-Evidenced Omission Recovery (`PhraseReview`)

Windowed ASR exhibits an empirical failure mode where decoding a longer final window silently omits a sentence that appeared consistently in earlier drafts, even when the final transcript is longer overall. `PhraseReview` tracks normalized alphanumeric keys from valid non-looping drafts on the inference queue and triggers bounded re-decoding when any of three signals fires at finalization:

1. **Shrinkage (`shrank`)**: Significant character loss relative to an earlier draft whose sample length `<=` the final phrase (`lost >= 5` and either `new <= 0.75 × old` or `lost >= 12`, or empty after `>= 3`).
2. **Displaced prefix (`displaced`)**: A prefix (`>= 8` chars) corroborated across two consecutive drafts (`b.key.starts(with: a.key)`) that disappeared from the final with `lost >= 7` and (`lost >= 0.5 × len` or `lost >= 12`).
3. **Sparse output (`sparse`)**: Final audio `>= 5.0 s` with `>= 3.0 s` of VAD-voiced frames yielding `< 1.6` alphanumeric characters per voiced second.

When triggered on phrases `>= 2.4 s`, `PhraseReview.resolve` retries with alternative audio boundaries within a strict window budget (`remaining = 6 - 2 × original.splits`), skipping silent sub-windows (`< 4` VAD voice centers):

- `.around(cuts)`: cuts anchored on the corroborated draft endpoint (and optionally the last still-matching prefix endpoint) so a quiet midpoint does not bisect the dropped clause.
- `.halves`, `.thirds`, or `.quarters` (for long sparse utterances `>= 12 s`, `>= 8 s` voiced) placed via `quietCut`.

A retry replaces the base decode only if it is complete, non-looping, gains `>= 3` (or `>= 5` for sparse) characters, retains `>= 75%` ordered character agreement with the base final, and improves agreement with the lost draft evidence (`>= 75%` coverage of the lost draft on a second retry). Draft text is **never spliced** into committed output—only decoded PCM enters the transcript. If recovery fails to corroborate the dropped passage, the row is marked `incomplete` and retains a single in-memory `reference` string for user inspection.

---

## 5. Speaker Diarization & Word-to-Speaker Alignment

### Streaming vs. Offline Nemotron 3 Execution ([`Speakers.swift`](../Sources/Speakers.swift))

Nemotron 3 Diarization maintains stateful speaker memory across streamed audio; feeding overlapping growing drafts repeatedly would corrupt its internal speaker statistics. DownEcho separates live and file execution into two paths:

- **Live path (`TRANSCRIBE_NEMOTRON3_DIAR_PRESET_LOW_LATENCY`)**: `Nemotron.identify` tracks a per-track monotonic `Prefix(id, zero, count)`:
  - During previews, only newly accumulated samples up to `Segmenter.safePrefix = (456 - 86) × 512 = 189,440` samples (11.84 s) are fed—the irreversible prefix guaranteed not to be trimmed if the utterance hits `limitFrames`.
  - On finalization, the remaining tail is fed followed by a one-time `19,200`-sample (1.2 s) zero lookahead pad (`Self.lookahead`), allowing the diarizer to emit trailing speaker activity even when playback stops. `positions[track]` advances by `pcm.count + 19_200`.
  - Consequently, the exact sample stream consumed by Nemotron is identical whether previews occurred or not.
- **File path (`TRANSCRIBE_NEMOTRON3_DIAR_PRESET_VERY_HIGH_LATENCY`)**: Raw resampled audio streams continuously (preserving natural pauses, without synthetic lookahead pads) via `appendFile`, returning `processed_ms` (`coveredMS`). Finalized phrases queue in `filePhrases` and drain only once `ceil(phrase.end × 1000) <= coveredMS` (or on final `transcribe_diarize_stream_flush`), keeping file diarization aligned to the true media clock under bounded semaphore memory.
- **Turn extraction**: Nemotron returns speaker-sorted, non-overlapping intervals per speaker (`speaker_id` `1...8`). `Nemotron.turns` slices `[start, end)` via binary search per speaker in `O(S log N)` time rather than scanning full session history.

### Auto-Language Japanese Timing Refinement (`TimedWord.refine`)

In `language == .auto`, Cohere Transcribe 2 can occasionally emit fewer than 5 coarse word timestamps for an entire multi-speaker Japanese passage. When `timing == true`, `alignment.count < 5`, `text.count >= 6`, and the text contains Hiragana/Katakana, `Decoder.decode` performs a single secondary pass (`splitsLeft = 0`) with `language = .ja` solely to obtain subword timing anchors. `TimedWord.refine` preserves the original auto-mode surface string verbatim and aligns alphanumeric characters via Swift's `CollectionDifference` (requiring `>= 80%` agreement), borrowing only monotonic `(start, end, characterOffset)` anchors so repeated words cannot match earlier clauses.

### Word-to-Speaker Assignment & Viterbi Stabilization (`SpeakerAlignment`)

Cohere's alignment head can omit punctuation or rare characters; therefore `SpeakerAlignment.split` treats `result.text` as authoritative and uses word timestamps exclusively to choose split indices:

1. **Subword guards (`insideWord`)**: Refuses splits inside ASCII words/contractions, consecutive katakana/prolonged marks (`ー`), numbers followed by Japanese counters (`人個枚時分秒回本歳件円年月日`), small kana, or immediately before punctuation.
2. **Simultaneous overlap qualification (`active`)**: For each word interval `[w.start, w.end)`, speakers are ranked by overlap duration. A secondary speaker is co-assigned only if:
   - `other >= 0.65 * best`, and
   - true simultaneous intersection with the primary speaker satisfies `together >= min(120, max(10, wordMs / 2))` ms and `together >= 0.5 * other`.
   This separates genuine concurrent speech from sequential speaker handoffs that straddle one token.
3. **Viterbi smoothing (`stabilize`)**: Runs dynamic programming over candidate raw spans within one VAD phrase to suppress fragmented speaker switches:
   - **State space**: All observed single speakers, plus a joint multi-speaker state *only* for sustained overlaps (`duration >= 1200 ms`, true concurrent audio `sharedMS >= 900 ms` and `>= 60%` of span duration, and `>= 2` alphanumeric characters).
   - **Emission cost** (in seconds of disagreement): `0` for an exact label match; `0.24 × d` for a single speaker compatible with a brief overlap; `0.60 × d` for a single speaker compatible with a sustained overlap; `1.0 × d` for a mismatch.
   - **Transition penalty** (in seconds equivalent, plus `+0.18` when entering a multi-speaker evidence span):

     | Boundary condition | Switch penalty (s) |
     | --- | --- |
     | Terminal punctuation (`。！？.!?…」`) | `0.12` |
     | Inter-word pause `>= 230 ms` | `0.16` |
     | Clause punctuation (`、，,;:`) | `0.24` |
     | Adjacent to sustained overlap, or pause `>= 130 ms` | `0.42` |
     | Mid-clause without pause (non-Japanese / Japanese) | `0.55` / `1.05` |

   - Adjacent spans decoded to the same state are merged into a single `Line`.
4. **Live preview speaker visibility (`previewLabels`)**: If Nemotron detects a new speaker for `>= 160 ms` within the trailing 1.8 s of a live preview before ASR produces word boundaries, up to 2 speaker IDs are appended to the preview label without fabricating text splits.

---

## 6. Presentation, Synchronized Replay, Export & Dictation

- **Decoupled UI publishing**: High-frequency telemetry (`InputLevels` throttled at 60 ms / ~16 Hz, `SessionStatistics` on 0.25 s / 2 s timers, `PlaybackCursor` on a 50 ms `AVAudioPlayer` timer publishing only on cue change) is isolated in separate `ObservableObject`s so meters, clocks, and playback ticks do not trigger transcript re-renders.
- **Incremental paragraph layout ([`TranscriptLayout.swift`](../Sources/TranscriptLayout.swift))**: Adjacent finalized cues sharing `(session, track, non-empty speakers)` are grouped into display `TranscriptBlock`s (capped at 16 cues and 420 UTF-16 code units, breaking on `incomplete` warning cues so review buttons target the exact cue). `DraftRows` tracks per-phrase provisional IDs across interleaved tracks, and `TranscriptChanges` retains a 32-entry revision log so `TranscriptLayout.update` rebuilds only the mutated suffix. Original `Line` cues remain the unit for replay highlighting, inline editing, and SRT export.
- **Synchronized replay & SRT round-trip ([`Replay.swift`](../Sources/Replay.swift), [`Subtitles.swift`](../Sources/Subtitles.swift))**: `MediaClip` stores cue time ranges relative to the clip's `origin` and resolves active cues at time `t` via binary search plus a `maxCueLength`-bounded backward scan to capture overlapping multi-track utterances. Exports write via `PrivateOutput.save` (temp file with `O_EXCL | O_NOFOLLOW | 0o600` + atomic `rename`); SRT exports pass through `Subtitles.validateExport` before replacing the destination. `Subtitles.read` enforces strict bounds (8 MiB file, 25,000 cues, 16,384 bytes/cue, 150,000 line breaks, `<= 8` speakers/cue, `O_NOFOLLOW`) and restores tracks/speakers without re-running VAD or diarization.
- **Double-⌘ dictation ([`Dictation.swift`](../Sources/Dictation.swift))**:
  - `CommandTaps` observes global `.flagsChanged` events for two taps on the same Command key (`kVK_Command` or `kVK_RightCommand`: hold `<= 0.29 s`, gap `<= 0.36 s`, total `<= 0.55 s`). It compares summed `CGEventSource.counterForEventType(.combinedSessionState, ...)` counts (`keyDown` + mouse clicks) to reject shortcuts and clicks without reading typed characters.
  - `DictationTarget` resolves and re-validates the focused `AXUIElement` (PID, window, document, element identity) and rejects secure inputs (`IsSecureEventInputEnabled()`, `kAXSecureTextFieldSubrole`). Dictated text accumulates in a separate `DictationBuffer` without touching the open transcript or WAV writer.
  - `PasteQueue` serializes pastes on the main queue after modifier release. `TemporaryPasteboard` backs up existing pasteboard items (aborting if `TransientType`, `ConcealedType`, `AutoGeneratedType`, or `> 16 MiB` is present), writes the payload with `TransientType` + `ConcealedType` (`currentHostOnly`), posts `⌘V` directly to the target PID (`postToPid`), and restores the original pasteboard after 550 ms if unmodified.

---

## 7. Known Limitations & Design Trade-offs

- **Mixed single-channel overlap**: All remote participants inside one call app share a single audio track. Nemotron can assign a joint label (`Speaker 1＋Speaker 2`) during sustained overlap, but a single-channel ASR stream can still drop words from one speaker during simultaneous speech.
- **Session- and track-scoped speaker IDs**: Speaker labels (`1...8`) are local to `(session, track)`. DownEcho does not store voice embeddings or re-identify speakers across separate tracks or sessions.
- **Shared browser audio processes**: Browser tabs backed by a single Core Audio helper process appear as one app track.
- **Viterbi smoothing vs. short backchannels**: High mid-clause switch penalties (`1.05 s` Japanese / `0.55 s` English) eliminate rapid label chatter, but can absorb brief interjections ("yeah", "うん") into the surrounding speaker.
- **WAV alignment skew ceiling**: `Recording` keeps a 2-second alignment ring; if clock skew between simultaneous inputs exceeds already-flushed blocks, recording aborts cleanly while preserving audio written up to that point.
- **Non-sandboxed local distribution**: Because Core Audio process taps, global Accessibility dictation, and ad hoc local builds conflict with App Sandbox restrictions, DownEcho relies on zero runtime networking, SHA-256-pinned build-time bundling, `0600` file writes, and pasteboard protection rather than OS-enforced sandboxing.
