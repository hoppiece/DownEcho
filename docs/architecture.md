# DownEcho Architecture

[日本語](architecture.ja.md) · [Models and papers](../README.md#models-and-licenses)

## Streaming recognition and stateful diarization

DownEcho converts each microphone or playback input to a separate 16 kHz mono stream. **Silero VAD** scores 32 ms frames. A short buffer preceding speech detection protects the first consonant. In automatic language mode, the segmenter allows a longer pause after brief playback utterances so that the next word can provide context.

![Two drafts and a final pass over one utterance. Cohere starts at the beginning each time. Nemotron continues from the previous boundary.](images/streaming-en.png)

**Cohere Transcribe 2** and **Haas-ja-v1.5** decode each growing utterance from the beginning. Later words can change earlier spelling and punctuation. The [inference queue](../Sources/Pipeline.swift) retains only the latest pending draft per input and gives final passes priority.

For Japanese, [Haas](../Sources/Haas.swift) runs offline Core ML recognition on each utterance. Core ML retains weights per input shape. DownEcho loads one window large enough for the longest segment and masks the padding on shorter turns. Filler reduction switches the decoder from `verbatim` to `intended` mode.

**Nemotron 3 Diarization** maintains speaker state per input. Repeating a prefix would count the same voice several times. During live capture the diarizer receives new samples once. DownEcho holds back the tail that could move into the next utterance until the boundary is known.

## Speaker echo in the microphone

With a microphone and one playback source, [normalized cross-correlation](../Sources/PlaybackReference.swift) estimates their relative delay. A [SpeexDSP](https://www.speex.org/docs/manual/speex-manual/node7.html) filter adapts to the acoustic path using a [variable learning rate during double talk](https://arxiv.org/abs/1602.08044). During startup, a sparse fit approximates the direct sound and early reflections. DownEcho accepts this estimate only when little energy remains after subtraction.

The [microphone processor](../Sources/MicrophoneProcessing.swift) passes the residual to speech detection to reduce duplicate captions. Strong reflections can survive, and a quiet interjection can be attenuated. Optional noise reduction targets stationary noise and [sustained high tones](https://ftp.esat.kuleuven.be/pub/stadius/vanwaterschoot/reports/08-216.pdf). Recording retains the original signals.

## Speaker boundaries and missing words

[Speaker alignment](../Sources/Speakers.swift) combines Nemotron activity intervals with Cohere word times or Haas token emission times (80 ms frames). A Viterbi pass assigns a sequence of labels across the utterance. Switching mid-clause costs more than switching after a pause or full stop. This reduces fragmented words but can absorb short acknowledgments into a longer turn. A mixed track can receive a joint speaker label during overlap, but it still yields one transcript.

If a phrase persists across drafts and disappears on the final pass, the [decoder](../Sources/Engine.swift) can change the boundaries and retry shorter intervals. The earlier drafts guide the retry and the comparison of candidates. Their text is never spliced into the final transcript.

## Translation across turns

**PLaMo 3 Translate** generates drafts with 0.8B and final translations with 2B. The [translation queue](../Sources/TranslationQueue.swift) prioritizes live speech over older subtitles. Both models receive up to three recent confirmed pairs from the same input and session. A preceding question about attendance, for example, gives the model a reason to translate “About thirty” as a headcount. Drafts and suspected gaps are excluded.

The [translator](../Sources/TranslationService/Translator.swift) runs in a sandboxed XPC service. It rebuilds the prompt for each request, reserves room for the translation, and fits the most recent examples first.

## Live scrolling and replay

DownEcho groups consecutive turns by the same speaker for display. [Recording](../Sources/Recording.swift) and SRT export preserve each cue’s original interval. When a draft shrinks, the [transcript view](../Sources/Design.swift) temporarily leaves some of the freed space below the last line. The next update fills that space, reducing vertical motion while the reader follows the conversation.
