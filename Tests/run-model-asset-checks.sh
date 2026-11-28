#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-model-checks.XXXXXX")"
trap 'rm -rf "$out"' EXIT
cache="${TMPDIR:-/tmp}/omn-model-swift-cache"
domain=(OpenMeetingNotes/Domain/{Meeting,RecordingAudio,Transcription,Diarization,SpeakerCorrections,SpeakerIdentity,AudioSelection,AudioImport,AudioExport,SeriesRecurrence,LanguagePreferences,ActiveAudioTimeline,TranscriptImport,TranscriptExport,LiveTranscript,ProviderConfiguration,NoteGeneration,NoteValidation,ModelCatalog,ModelAssets,TranscriptionDefaults}.swift)
swiftc -module-cache-path "$cache" "${domain[@]}" Tests/ModelCatalogCheck.swift -o "$out/catalog"
"$out/catalog" OpenMeetingNotes/Resources/model-catalog.json
swiftc -module-cache-path "$cache" "${domain[@]}" OpenMeetingNotes/Infrastructure/LocalModelAssetRepository.swift Tests/LocalModelAssetRepositoryCheck.swift -o "$out/assets"
"$out/assets"
swiftc -module-cache-path "$cache" "${domain[@]}" OpenMeetingNotes/Application/{ModelAssetService,DiarizationModelAssets}.swift OpenMeetingNotes/Features/Models/ModelLibraryModel.swift Tests/ModelLibraryModelCheck.swift -o "$out/library"
"$out/library" OpenMeetingNotes/Resources/model-catalog.json
echo 'Model asset checks passed.'
