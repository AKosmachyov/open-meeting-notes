# Open Meeting Notes — Local Meeting Recorder & Transcription for macOS

Open Meeting Notes is a Mac app for recording meetings, transcribing audio on-device, and generating AI meeting notes with a provider you choose.

Use it to capture calls, transcribe an interview from an audio file, or turn a standup transcript into notes using a reusable prompt. Recording works directly on the Mac without inviting a meeting bot.

[Build from source](#build-from-source) · [Record your first meeting](#record-your-first-meeting) · [Privacy and storage](#privacy-and-storage)

![OpenMeetingNotes showing microphone and app audio controls, the meeting history, and a timestamped transcript with speaker labels](docs/validation/2026-11-09-quiet-controls/home.png)

## What you can do

- **Record microphone and system audio separately.** Capture all system sound or choose one application. Review recordings in your local history, control active capture from the menu bar, and recover committed audio chunks after an interruption.
- **Transcribe meetings on-device.** Get live captions with a supported local model, then transcribe the saved recording again without replacing the source audio. The model library includes Apple Speech and downloadable options for file transcription, including Whisper.
- **See who spoke when.** Use speaker diarization to label segments, review and rename speakers, and optionally recognize saved voices in later meetings with a compatible local model.
- **Generate AI meeting notes from a transcript.** Start with a template for a 1:1, standup, or interview, or write your own. Preview the prompt and confirm what will be sent to your configured Claude or OpenAI-compatible provider. Each generated note keeps a copy of the prompt used.
- **Import, edit, and export.** Import PCM WAV, PCM CAF, or unprotected AAC M4A. Play back and trim a selection while keeping the original recording. Export PCM WAV, including individual source tracks, and import or export transcripts as UTF-8 text or supported WebVTT. [Supported formats](docs/import-export-formats.md)

## Build from source

**Requirements** · macOS 27 or later and Xcode 27. Development builds have been tested on Apple Silicon.

1. Open `OpenMeetingNotes.xcodeproj` in Xcode.
2. Select the `OpenMeetingNotes` scheme and your development team under **Signing & Capabilities**. Use `dev.openmeetingnotes` as the development bundle identifier.
3. Run the Debug build. Use the same signed app identity for subsequent builds to retain macOS recording permissions.

After configuring signing, you can also build from the repo root.

```sh
xcodebuild \
  -project OpenMeetingNotes.xcodeproj \
  -scheme OpenMeetingNotes \
  -configuration Debug \
  -derivedDataPath /tmp/omn-signed-build \
  PRODUCT_BUNDLE_IDENTIFIER=dev.openmeetingnotes \
  build
```

The build resolves a pinned SwiftPM binary dependency. Initial setup may need internet access for that dependency and for any speech models you download.

## Privacy and storage

Recordings and meeting metadata live in the app's sandboxed Application Support directory under `OpenMeetingNotes`, alongside downloaded models and local voice profiles. Provider credentials are stored in the macOS Keychain. Deleting a meeting removes its app-owned data.

With a supported local model and the required assets already installed, you can transcribe without uploading audio. The confirmation dialog shows the provider, model, destination, and what will be sent. Remote requests may incur provider charges. [Remote transcription](docs/remote-transcription-decision.md) · [Saved voice profiles](docs/saved-voice-recognition.md)

## License

Runtime components retain their own terms. See the [transcribe.cpp license](Packages/TranscribeRuntime/LICENSE), [third-party notices](Packages/TranscribeRuntime/THIRD-PARTY-LICENSES.md), [Community1Runtime license](Packages/Community1Runtime/LICENSE), and [WeSpeakerRuntime license](Packages/WeSpeakerRuntime/LICENSE). Downloadable models have their own terms, listed in the [model catalog](OpenMeetingNotes/Resources/model-catalog.json).
