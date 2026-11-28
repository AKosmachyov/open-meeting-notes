#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-saved-voice.XXXXXX")"
trap 'rm -rf "$out"' EXIT
domain=(OpenMeetingNotes/Domain/{Meeting,RecordingAudio,Transcription,Diarization,SpeakerCorrections,SpeakerIdentity,AudioSelection,AudioImport,AudioExport,SeriesRecurrence,LanguagePreferences,ActiveAudioTimeline,TranscriptImport,TranscriptExport,LiveTranscript,ProviderConfiguration,NoteGeneration,NoteValidation}.swift)
swiftc -module-cache-path "${TMPDIR:-/tmp}/omn-core-swift-cache" "${domain[@]}" OpenMeetingNotes/Application/{RecordingRecoveryPlan,SpeakerVoiceSamplePlanner,SpeakerIdentityWorkRegistry,SavedVoiceService}.swift OpenMeetingNotes/Infrastructure/LocalMeetingRepository.swift Tests/SavedVoiceServiceCheck.swift -o "$out/saved-voices"
"$out/saved-voices"
