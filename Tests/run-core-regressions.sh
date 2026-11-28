#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-core.XXXXXX")"
trap 'rm -rf "$out"' EXIT
cache="${TMPDIR:-/tmp}/omn-core-swift-cache"
bridge=Packages/Community1Runtime/Sources/Community1CoreMLBridge
clang -fobjc-arc -I "$bridge/include" "$bridge/Community1CoreMLBridge.m" \
    Tests/Community1CoreMLPredictionCheck.m -framework CoreML -framework Foundation -o "$out/coreml-prediction"
"$out/coreml-prediction"
swiftc -module-cache-path "$cache" OpenMeetingNotes/Infrastructure/LocalModelTranscriptMerger.swift Tests/LocalModelTranscriptMergerCheck.swift -o "$out/transcript-merger"
"$out/transcript-merger"
domain=(OpenMeetingNotes/Domain/{Meeting,RecordingAudio,Transcription,Diarization,SpeakerCorrections,SpeakerIdentity,AudioSelection,AudioImport,AudioExport,SeriesRecurrence,LanguagePreferences,ActiveAudioTimeline,TranscriptImport,TranscriptExport,LiveTranscript,ProviderConfiguration,NoteGeneration,NoteValidation}.swift)
repo=(OpenMeetingNotes/Application/RecordingRecoveryPlan.swift OpenMeetingNotes/Infrastructure/LocalMeetingRepository.swift)
run_check() {
    local name="$1"; shift
    swiftc -module-cache-path "$cache" "${domain[@]}" "$@" -o "$out/$name"
    "$out/$name"
}
for check in RepositoryChangeCheck DiarizationStoreCheck SeriesStoreCheck AudioSelectionCheck TranscriptImportStoreCheck NoteValidationCheck NoteEditingCheck SpeakerCorrectionCheck; do
    run_check "$check" "${repo[@]}" "Tests/$check.swift"
done
for check in TranscriptImportCheck TranscriptExportCheck; do
    run_check "$check" "Tests/$check.swift"
done
run_check DiarizationAvailabilityCheck "${repo[@]}" OpenMeetingNotes/Application/DiarizationJobRunner.swift Tests/DiarizationAvailabilityCheck.swift
run_check SpeakerVoiceSamplePlannerCheck OpenMeetingNotes/Application/SpeakerVoiceSamplePlanner.swift Tests/SpeakerVoiceSamplePlannerCheck.swift
run_check TranscriptCrossSourceDuplicatesCheck Tests/TranscriptCrossSourceDuplicatesCheck.swift
run_check TranscriptSpeakerIndexCheck Tests/TranscriptSpeakerIndexCheck.swift
run_check SpeakerIdentityCheck OpenMeetingNotes/Infrastructure/LocalSpeakerEnrollmentStore.swift Tests/SpeakerIdentityCheck.swift
run_check SpeakerIdentityCorrectionCheck "${repo[@]}" OpenMeetingNotes/Application/{SpeakerVoiceSamplePlanner,SpeakerIdentityWorkRegistry,SpeakerIdentityService}.swift OpenMeetingNotes/Infrastructure/LocalSpeakerEnrollmentStore.swift Tests/SpeakerIdentityCorrectionCheck.swift
run_check SavedVoiceServiceCheck "${repo[@]}" OpenMeetingNotes/Application/{SpeakerVoiceSamplePlanner,SpeakerIdentityWorkRegistry,SavedVoiceService}.swift Tests/SavedVoiceServiceCheck.swift
run_check SpeakerIdentityWorkRegistryCheck OpenMeetingNotes/Application/SpeakerIdentityWorkRegistry.swift Tests/SpeakerIdentityWorkRegistryCheck.swift
run_check SeriesProfileCleanupCheck "${repo[@]}" OpenMeetingNotes/Application/{SpeakerIdentityWorkRegistry,SeriesProfileCoordinator}.swift Tests/SeriesProfileCleanupCheck.swift
run_check SeriesProfileStorageIntegrationCheck "${repo[@]}" OpenMeetingNotes/Application/{SpeakerIdentityWorkRegistry,SeriesProfileCoordinator}.swift OpenMeetingNotes/Infrastructure/LocalSpeakerEnrollmentStore.swift Tests/SeriesProfileStorageIntegrationCheck.swift
run_check SleepAcknowledgementTrackerCheck OpenMeetingNotes/Application/SleepAcknowledgementTracker.swift Tests/SleepAcknowledgementTrackerCheck.swift
run_check ProviderConfigurationCheck OpenMeetingNotes/Infrastructure/LocalProviderConfigurationStore.swift Tests/ProviderConfigurationCheck.swift
run_check ProviderSettingsModelCheck OpenMeetingNotes/Application/ProviderConnectionTesting.swift OpenMeetingNotes/Features/Providers/ProviderSettingsModel.swift Tests/ProviderSettingsModelCheck.swift
run_check ProviderNoteAdapterCheck OpenMeetingNotes/Infrastructure/ProviderNoteAdapters.swift Tests/ProviderNoteAdapterCheck.swift
run_check NoteTemplatesCheck OpenMeetingNotes/Infrastructure/UserDefaultsNoteTemplates.swift OpenMeetingNotes/Features/Settings/NoteTemplatesModel.swift Tests/NoteTemplatesCheck.swift
run_check OpenAITranscriptionContractCheck OpenMeetingNotes/Infrastructure/OpenAITranscriptionContract.swift Tests/OpenAITranscriptionContractCheck.swift
run_check ImportAudioStagingCheck OpenMeetingNotes/Infrastructure/ImportAudioStaging.swift Tests/ImportAudioStagingCheck.swift
run_check TranscriptFileReaderCheck OpenMeetingNotes/Infrastructure/MacTranscriptFileReader.swift Tests/TranscriptFileReaderCheck.swift
run_check ExportPublisherCheck OpenMeetingNotes/Infrastructure/ExportPublisher.swift Tests/ExportPublisherCheck.swift
run_check LiveSpeakerAudioConverterCheck OpenMeetingNotes/Infrastructure/LiveSpeakerAudioConverter.swift Tests/LiveSpeakerAudioConverterCheck.swift
run_check LocalModelAudioReaderCheck OpenMeetingNotes/Infrastructure/LocalModelAudioReader.swift Tests/LocalModelAudioReaderCheck.swift
run_check AudioWaveformCheck "${repo[@]}" OpenMeetingNotes/Application/PlaybackPlan.swift OpenMeetingNotes/Infrastructure/AudioWaveform.swift Tests/AudioWaveformCheck.swift
python3 - "$out/tone.wav" <<'PY'
import math,struct,sys,wave
with wave.open(sys.argv[1], 'wb') as output:
    output.setnchannels(1); output.setsampwidth(2); output.setframerate(16000)
    output.writeframes(b''.join(struct.pack('<h', round(100 * math.sin(2 * math.pi * 440 * n / 16000))) for n in range(48000)))
PY
afconvert -f caff -d LEI16 "$out/tone.wav" "$out/tone.caf"
afconvert -f m4af -d aac "$out/tone.wav" "$out/tone.m4a"
provider=(OpenMeetingNotes/Infrastructure/{LocalProviderConfigurationStore,ProviderNoteAdapters}.swift)
run_check NoteGenerationFlowCheck "${repo[@]}" "${provider[@]}" OpenMeetingNotes/Application/NoteGenerationRunner.swift Tests/NoteGenerationFlowCheck.swift
swiftc -module-cache-path "$cache" "${domain[@]}" "${repo[@]}" "${provider[@]}" OpenMeetingNotes/Application/{ProcessingCoordinator,TranscriptOverlapReconciler,StartStoredTranscription,RemoteTranscriptionFlow}.swift OpenMeetingNotes/Infrastructure/{OpenAITranscriptionContract,OpenAIFileTranscriber,LocalModelAudioReader}.swift Tests/RemoteTranscriptionFlowCheck.swift -o "$out/remote-flow"
"$out/remote-flow" "$out/tone.caf"
swiftc -module-cache-path "$cache" "${domain[@]}" "${repo[@]}" "${provider[@]}" OpenMeetingNotes/Infrastructure/{OpenAITranscriptionContract,OpenAIFileTranscriber,LocalModelAudioReader}.swift Tests/OpenAIFileTranscriberCheck.swift -o "$out/remote-file"
"$out/remote-file" "$out/tone.caf"
media=("${repo[@]}" OpenMeetingNotes/Application/{PlaybackPlan,DeleteMeeting}.swift OpenMeetingNotes/Infrastructure/{ImportAudioStaging,AudioFileImporter,RecordingChunkWriter,DescriptorCAFWriter,OwnedAudioDeletion,AudioExportRenderer,ExportPublisher}.swift)
swiftc -module-cache-path "$cache" "${domain[@]}" "${media[@]}" Tests/AudioImportCheck.swift -o "$out/audio-import"
"$out/audio-import" "$out/tone.wav" "$out/tone.caf" "$out/tone.m4a"
swiftc -module-cache-path "$cache" "${domain[@]}" "${media[@]}" Tests/MediaRoundTripCheck.swift -o "$out/media"
"$out/media" "$out/tone.caf"
swiftc -module-cache-path "$cache" "${domain[@]}" "${media[@]}" Tests/AudioExportRendererCheck.swift -o "$out/audio-export"
"$out/audio-export" "$out/tone.caf"
swiftc -module-cache-path "$cache" "${domain[@]}" "${repo[@]}" OpenMeetingNotes/Application/{AudioPlayback,PlaybackPlan}.swift OpenMeetingNotes/Features/MeetingDetail/PlaybackModel.swift Tests/PlaybackModelCheck.swift -o "$out/playback"
"$out/playback"
echo 'Core regression checks passed.'
