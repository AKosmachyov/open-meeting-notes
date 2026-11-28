# Repository Guidelines

## Project Structure & Module Organization

`OpenMeetingNotes/` contains the macOS SwiftUI app: `Domain/` holds domain models, `Application/` coordinates use cases, `Infrastructure/` implements system and storage services, and `Features/` contains UI screens. Shared UI components are in `DesignSystem/`; assets and model metadata are in `Assets.xcassets` and `Resources/`. Local Swift packages live in `Packages/`, signing and app configuration in `Config/`, and standalone checks and fixtures in `Tests/`. Design decisions, validation evidence, and the task backlog are in `docs/`.

## Build, Test, and Development Commands

- Open `OpenMeetingNotes.xcodeproj`, select the `OpenMeetingNotes` scheme and a development team, then run the Debug configuration. Development targets macOS 27 or later.
- `xcodebuild -project OpenMeetingNotes.xcodeproj -scheme OpenMeetingNotes -configuration Debug -derivedDataPath /tmp/omn-signed-build PRODUCT_BUNDLE_IDENTIFIER=dev.openmeetingnotes build` builds the main app with its stable development identity.
- `Tests/run-core-regressions.sh` runs synthetic domain, storage, media, and provider checks.
- `Tests/run-transcription-reliability-checks.sh` runs transcription reliability checks; `Tests/run-recording-session-model-check.sh` checks recording presentation and interruption handling.
- `Tests/run-provider-loopback-checks.sh` exercises provider networking against a local server. See `README.md` for further suites and limitations.

## Coding Style & Testing

Follow the surrounding Swift style: four-space indentation, `UpperCamelCase` types, and `lowerCamelCase` functions and properties. Keep feature UI, domain rules, and infrastructure responsibilities in their existing layers. Name standalone checks `*Check.swift` and fixture apps `*FixtureApp.swift`; add focused checks for meaningful behavior and run the relevant scripts. No repository-wide coverage threshold or formatter is documented. Synthetic checks do not replace signed-app, hardware, accessibility, or live-provider validation; report what was actually exercised.

## Commit & Pull Request Guidelines

Recent commits use short, imperative subjects, such as `Allow exporting individual audio sources`. Keep changes focused. Pull requests should explain the behavior and motivation, link relevant issues or backlog tasks, and list checks and remaining limitations. Include screenshots or recordings for visible UI changes.

## App Identity & Security

Reuse a consistent signing identity and only these bundle identifiers to preserve macOS and Computer Use permissions:

- `dev.openmeetingnotes`: main app, development, previews, and UI checks.
- `dev.openmeetingnotes.fixture`: separate fixture apps.
- `dev.openmeetingnotes.testing`: separate test apps when needed.

Override the project placeholder when building; do not create task-specific bundle identifiers. Ask the user before introducing another identity. Keep the sandbox enabled and never commit credentials; provider secrets belong in Keychain.
