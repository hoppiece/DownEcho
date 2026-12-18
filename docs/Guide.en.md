# DownEcho on Mac

DownEcho transcribes speech on Apple silicon Macs running macOS 15 or later. After the initial build, the app can run offline. See the [build instructions](../README.md) and [contributor guide](../CONTRIBUTING.md).

Choose **Settings → App language → English** to switch the interface. Select **System Default** to follow macOS. System menus, permission prompts and file dialogs use the language set by macOS. The sidebar’s **Language** setting controls transcription separately. Choose Auto, English or Japanese. Existing text and speaker names are preserved.

## Dictate into an editor

1. Allow DownEcho in **System Settings → Privacy & Security → Accessibility** and grant microphone access when prompted.
2. Click an editable field in another app. Tap and release the same ⌘ key twice without pressing another key. Speak when the destination appears.
3. Double-tap ⌘ again to stop. Keep the field focused until insertion finishes.

Choose **Settings → Dictation** to insert after each utterance, insert when stopped or disable the shortcut. DownEcho temporarily uses the clipboard and cancels pending insertions if the target changes. It avoids protected fields and protected clipboard items. If insertion fails, use **Audio → Copy Last Dictation**. **Clear Last Dictation**, starting a new document and quitting clear that recovery copy. Dictation stays separate from the open transcript and never saves a WAV.

## Transcribe audio

- The default is **Microphone + Mac**. Select **Microphone**, **Mac Audio** or **Microphone + Mac**. Start playback before choosing one or more source apps. DownEcho can separate apps, but tabs in the same browser share a source. System audio recording requires its own permission.
- Click **Start** or press ⌃⌥Space. Muting a call does not mute DownEcho’s microphone. Get the participants’ consent before recording.
- **Save audio** writes a WAV in the folder you choose. In Settings, set **Menu bar icon** to **Always**, **While active** (default) or **Never**. The waveform moves during processing. A pulsing red dot indicates recording. Minimize the window to keep recording. Closing it stops live capture.
- **Identify speakers** distinguishes up to eight speakers per source. Click a name to change it throughout the session. Click a timestamp to switch between elapsed time and time of day.
- Scroll up to read earlier text. **Latest** resumes automatic scrolling. If the final transcript may have dropped words, DownEcho checks the audio again using different boundaries. Select the warning triangle to review a segment, copy the draft or play the recording after capture stops. Drafts are excluded from exports.
- **Reduce filler words** is off by default. Enable it for Clean mode. Open **Settings → Models and Licenses** for the local speech recognition, voice detection and speaker identification models.

## Save and replay

| Shortcut | Action |
| --- | --- |
| ⌘O | Open audio, subtitles, or a matching pair |
| ⌘S | Save SRT for a single matching recording or timestamped TXT otherwise |
| ⇧⌘S | Export subtitles |
| ⌥⌘P | Play or pause |
| ⌥⌘← / ⌥⌘→ | Go back or forward five seconds |
| ⌘N | Clear the current document after confirmation |

Save before starting a new document. The app keeps transcripts in memory until you export them. To restore synced playback, keep the WAV and SRT together with the same base name or select both when opening. For a document with several recordings, choose each recording in the playback menu and use **Save Subtitles for This Audio**. This gives each file its own time origin. DownEcho does not upload recordings or text. If you choose a cloud-synced folder, that service may sync your saved files.


## During transcription

Language and filler reduction apply to the next utterance. Speaker identification can also change during live capture. File processing keeps its initial speaker setting for the entire recording. Stop capture before changing devices, sources, WAV recording or the destination folder.

The status bar shows resident memory (RSS). Click it to see the memory footprint as well. Recognition speed uses up to five recent segments. It counts overlapping audio once and includes time spent on drafts, final results and speaker identification. Waiting for speech, voice detection, queueing and rendering are excluded.

If macOS shows an old copy as enabled, use **Show This Copy of DownEcho in Finder** in the permission dialog. Remove the old entry in Accessibility, add this copy and choose **Check Again**.
