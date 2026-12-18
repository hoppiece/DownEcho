# Audio processing in DownEcho

[日本語](architecture.ja.md) · [Models and papers](../README.md#models-and-licenses)

## Updating a draft without replaying audio to the diarizer

DownEcho converts the microphone and each playback source to separate 16 kHz mono streams. Silero VAD scores 32 ms frames. While a person is still speaking, each draft covers more audio than the last. The two models handle that growing window differently.

![Two drafts and a final pass over one utterance. Cohere starts at the beginning each time. Nemotron continues from the previous boundary.](images/streaming-en.png)

**Cohere Transcribe 2** decodes the utterance from the beginning. Later words can change the spelling or punctuation of earlier ones. The inference queue keeps only the newest pending draft per track and gives final passes priority.

**Nemotron 3 Diarization** remembers speakers across updates on each track. Feeding it the entire window again would count the same voice several times. DownEcho advances the stream once through the samples guaranteed to survive a boundary change. It holds back any tail that might move into the next utterance. For audio files, the diarizer receives a continuous stream including silence. A transcript waits until speaker predictions cover its end time.

[Scheduling](../Sources/Pipeline.swift) · [Speaker state](../Sources/Speakers.swift)

With one playback source and a microphone, DownEcho keeps up to 20 seconds of [playback audio](../Sources/PlaybackReference.swift) in memory. It estimates the delay and checks the waveform and its first difference across active windows. Only close matches suppress the microphone cue. The recording uses the original audio. Reverberation can leave duplicates, and quiet speech masked by playback can be missed.

## Where to change speakers

Word timestamps and speaker activity determine where to cut the original ASR string. When automatic language detection yields very few timestamps for a Japanese passage, a second pass with Japanese selected can supply finer timing. Only the timing is borrowed. Punctuation and characters without timestamps stay in the original text.

Switching speakers on every brief overlap can split a word in two. A Viterbi pass chooses a sequence of labels for the whole utterance. A change after a pause or a full stop costs less than a change mid-clause. This can absorb a short interjection into a longer turn. Sustained overlap can receive a joint label, but a single mixed track still produces one transcript.

## When a clause disappears

If a phrase persists across drafts and vanishes on the final pass, the [decoder](../Sources/Engine.swift) can split the audio near the disputed passage or a low-energy boundary. It compares the shorter decodes against both the original final text and the missing passage. Draft text is never spliced into the transcript.

Recording uses a common clock before speech segmentation. Grouping consecutive turns on screen preserves each cue’s original interval for [playback](../Sources/Recording.swift) and SRT export. Opening the audio and its matching SRT restores synchronization without running the models again.

## Translation across turns

The 0.8B draft and 2B final models receive up to three confirmed source–translation pairs from the same session and input. [DownEcho selects the pairs](../Sources/TranslationQueue.swift) at dispatch time in transcript order. Unresolved drafts, flagged gaps and unchanged text stay out. The XPC service builds a PFML3 speech prompt for each request and drops older examples before reducing space for the current translation. For automatic switching, the current source language comes first in every pair.
