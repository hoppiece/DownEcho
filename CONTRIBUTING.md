# Contributing to DownEcho

Use an Apple silicon Mac with macOS 15 or later and Xcode Command Line Tools.
Run `./build.sh unit` for every change. It checks the application and tests
timeline mapping, speaker assignment, draft replacement, recording, shortcuts
and subtitle handling without downloading model weights.

Run `./build.sh test` for changes to capture, segmentation, recognition or
diarization. It uses the macOS Kyoko and Daniel voices to create temporary
test clips. Install these voices in System Settings if needed.

- `./build.sh test .build --haas "$HOME/Library/Application Support/DownEcho/Haas-ja-v1.5-fp16"`
  also checks Japanese drafts, token timing, filler reduction and teardown after
  you install Haas from Settings → Transcription. The tests never download optional weights.
- `./build.sh test .build --overlap` simulates simultaneous speech at real speed.
- `./build.sh test .build --compare` feeds the same continuous mix to both
  Nemotron presets. It counts 50 ms frames with both source waveforms above
  −40 dBFS RMS, frames with simultaneous speaker predictions at their midpoint,
  and the intersection. This is a diagnostic for overlap detection. The energy
  proxy has no human annotations and cannot measure speaker identity or DER.
- `./build.sh test .build --long` exercises an extended playback session.
- `./build.sh test .build --pasteboard` also checks a private pasteboard.

Use synthetic inputs in tests and bug reports. Omit recordings, transcripts,
speaker names, screenshots of conversations, local paths and device IDs.
Describe the macOS version, input type, language mode, expected behavior and
observed result. A count of speaker changes alone cannot establish accuracy.

## Translation

`./build.sh translation` starts the sandboxed XPC service with a test host and
checks IPC without model weights. After installing the optional models through
DownEcho and reviewing PFN’s terms, run `./build.sh translation .build --models`
to check Japanese, English and automatic translation with both sizes.

The host keeps license receipts tied to the model hashes and license revision.
Update the pinned files in `TranslationModels.swift` and the notices together.
The service receives a read-only descriptor for a verified GGUF, one cue and up to
three confirmed pairs per request. Keep its sandbox free of network and user-file entitlements.
Test a new translation against a late draft, a changed language and an edit.

## Code layout

- `Capture.swift` handles Core Audio and microphone input. `Recording.swift`
  maintains the recording timeline.
- `Pipeline.swift` serializes feature extraction and inference on separate
  queues. Deliver events on the main queue. Keep model sessions on their
  owning queue and release them before Metal shuts down.
- `PlaybackReference.swift` aligns render and capture clocks. `MicrophoneProcessing.swift`
  processes mic audio on the signal queue before VAD. Preserve raw recording samples
  and drain pending frames on switches and stop. `Scripts/build-audio.sh` builds the
  verified SpeexDSP source with the system compiler.
- `Engine.swift` segments and decodes audio. `Speakers.swift` maps speaker
  intervals to character boundaries. Preserve the complete ASR string.
- `Studio.swift` controls sessions. `Dictation.swift` manages shortcuts and
  paste operations. `Subtitles.swift` and `Replay.swift` handle replay.
- `DownEcho.swift`, `Controls.swift` and `Design.swift` contain the SwiftUI
  and AppKit views. `TranscriptLayout.swift` groups consecutive cues for display.
  `StatusMenu.swift` owns the menu bar item.
- `Localization.swift` selects the UI language independently of the model.
  Use `L("…")` for built-in text. Keep keys and placeholders in sync across
  `Resources/{ja,en}.lproj`. Keep preference values and subtitle parsing
  compatible with older versions. Leave user text and custom names intact.

When updating a dependency, verify its origin, revision and SHA-256,
review its license, update `Dependencies.lock` and `Resources/Licenses/`,
and run the full test suite. Never commit downloaded weights or frameworks.
Update the [architecture notes](docs/architecture.md) when the pipeline changes.

## Local builds

Run `make install` on macOS to build the on-demand model variant and update
DownEcho. It prefers an existing copy in `/Applications`, then
`~/Applications`. Use `make install INSTALL_DIR="$HOME/Applications"` to
choose a directory. The script verifies a staged bundle, requests a normal
quit from the copy at that path, swaps the bundles on the same volume and
reopens the app if it was running. A pending save or recording prompt needs
an answer in DownEcho. The installer never force-quits the app.
If macOS App Management blocks replacement, the command exits with an
error and prints a folder containing the verified app and a shortcut to
the destination. Open the folder in Finder and drag DownEcho onto the
shortcut to finish the update.

For an existing signed copy, the installer matches the leaf certificate to
a local signing identity. It stops if the identity is unavailable. A new
installation or an ad hoc copy defaults to ad hoc signing. Set
`DOWNECHO_SIGN_IDENTITY` to choose another local identity, or explicitly
use `-` for ad hoc. Changing signatures may require granting macOS permissions
again. Local installs do not submit builds for notarization.

Manual transcript history lives under
`~/Library/Application Support/DownEcho/History`. Each entry is an atomic
snapshot with a short JSON header for listing. Keep test snapshots in a
temporary directory and use synthetic audio. Audio files stay in place.

The second argument to `build.sh` sets the cache and build directory. In
`app` mode the optional third argument sets the destination, which must end
in `DownEcho.app`. Quit the existing copy before replacing it.

The build uses ad hoc signing by default. Rebuilding can invalidate macOS
permission grants. Set `DOWNECHO_SIGN_IDENTITY` to a local signing identity
name or hash to keep a consistent identity. The script does not request a
secure timestamp or notarization. If Accessibility lists an older build,
remove it and add the running copy using **Show This Copy of DownEcho in Finder**.

## Releases

Run `./build.sh distribution` followed by `./Scripts/package.sh` to test the
downloadable ZIP. This variant embeds the pinned model manifest. The default
build continues to bundle the weights. Test first launch with a clean model
directory, cancellation, a damaged file and an offline relaunch.

Use a GitHub environment named `apple-release` restricted to `v*` tags.
Only trusted maintainers should be able to create or move release tags.
Configure the environment variable `APPLE_TEAM_ID` and four secrets.

- `APPLE_CERTIFICATE_P12` holds the base64 PKCS#12 for one Developer ID
  Application identity, including its private key.
- `APPLE_CERTIFICATE_PASSWORD` unlocks the PKCS#12.
- `APPLE_ID` and `APPLE_APP_SPECIFIC_PASSWORD` authorize Apple notarization.

Update both version fields in `Info.plist`. Once the macOS checks pass on
main, push a tag matching the marketing version, e.g. `v1.0.0`. CI checks
that the tagged commit belongs to main's first-parent history. A separate
macOS runner signs both frameworks, the XPC service and the app, deletes its temporary keychain,
submits the app to Apple and staples the ticket. The workflow extracts the
final ZIP and verifies its signatures, entitlements, ticket and Gatekeeper
assessment before publishing the archive, SHA-256 checksum and provenance.
