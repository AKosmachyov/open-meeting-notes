#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
cache_dir="${TMPDIR:-/tmp}/omn-reliability-swift-cache"
output_dir="$(mktemp -d "${TMPDIR:-/tmp}/omn-reliability.XXXXXX")"
trap 'rm -rf "$output_dir"' EXIT
common=(OpenMeetingNotes/Domain/Meeting.swift OpenMeetingNotes/Domain/RecordingAudio.swift OpenMeetingNotes/Domain/Transcription.swift OpenMeetingNotes/Domain/Diarization.swift OpenMeetingNotes/Domain/SpeakerCorrections.swift OpenMeetingNotes/Domain/SpeakerIdentity.swift OpenMeetingNotes/Domain/AudioSelection.swift OpenMeetingNotes/Domain/ActiveAudioTimeline.swift OpenMeetingNotes/Domain/TranscriptImport.swift OpenMeetingNotes/Domain/ProviderConfiguration.swift OpenMeetingNotes/Domain/NoteGeneration.swift OpenMeetingNotes/Domain/NoteValidation.swift OpenMeetingNotes/Domain/SeriesRecurrence.swift OpenMeetingNotes/Domain/LanguagePreferences.swift OpenMeetingNotes/Application/RecordingRecoveryPlan.swift OpenMeetingNotes/Infrastructure/LocalMeetingRepository.swift)
live=(OpenMeetingNotes/Domain/LiveTranscript.swift OpenMeetingNotes/Application/RecordingPipeline.swift OpenMeetingNotes/Application/RecordingSessionCoordinator.swift OpenMeetingNotes/Application/LiveTranscriptionCoordinator.swift OpenMeetingNotes/Application/LiveSourceSwitchboard.swift OpenMeetingNotes/Application/LiveSessionRegistry.swift OpenMeetingNotes/Infrastructure/LiveTranscriptSidecarStore.swift OpenMeetingNotes/Infrastructure/RecordingChunkWriter.swift OpenMeetingNotes/Infrastructure/DescriptorCAFWriter.swift OpenMeetingNotes/Infrastructure/RecordingWriterIngress.swift OpenMeetingNotes/Infrastructure/RecordingAudioRouter.swift)
resume=(OpenMeetingNotes/Application/ProcessingCoordinator.swift OpenMeetingNotes/Application/TranscriptOverlapReconciler.swift OpenMeetingNotes/Application/StartStoredTranscription.swift OpenMeetingNotes/Application/ResumeStoredTranscription.swift)
swiftc -module-cache-path "$cache_dir" "${common[@]}" OpenMeetingNotes/Application/{TranscriptionCapabilityCheck,TranscriptionFeedback}.swift Tests/TranscriptionContractCheck.swift -o "$output_dir/contracts"
"$output_dir/contracts"
swiftc -module-cache-path "$cache_dir" "${common[@]}" "${resume[@]}" Tests/StartStoredTranscriptionCheck.swift -o "$output_dir/start"
"$output_dir/start"
swiftc -module-cache-path "$cache_dir" "${common[@]}" "${resume[@]}" OpenMeetingNotes/Application/RetryStoredTranscription.swift Tests/RetryStoredTranscriptionCheck.swift -o "$output_dir/retry"
"$output_dir/retry"
swiftc -module-cache-path "$cache_dir" "${common[@]}" OpenMeetingNotes/Application/LanguageAvailability.swift OpenMeetingNotes/Features/Language/MeetingLanguageModel.swift OpenMeetingNotes/Infrastructure/UserDefaultsLanguagePreferences.swift Tests/LanguagePreferencesCheck.swift -o "$output_dir/language"
"$output_dir/language"
swiftc -module-cache-path "$cache_dir" "${common[@]}" "${live[@]}" Tests/LiveTranscriptionCoordinatorCheck.swift -o "$output_dir/live-startup"
"$output_dir/live-startup"
swiftc -module-cache-path "$cache_dir" "${common[@]}" "${live[@]}" OpenMeetingNotes/Application/LiveRecordingSessionSegment.swift Tests/LiveRecordingIntegrationCheck.swift -o "$output_dir/failure"
"$output_dir/failure"
swiftc -module-cache-path "$cache_dir" "${common[@]}" "${live[@]}" Tests/LiveTranscriptionNoticeCheck.swift -o "$output_dir/notice"
"$output_dir/notice"
swiftc -module-cache-path "$cache_dir" "${common[@]}" "${live[@]}" OpenMeetingNotes/Application/SwitchableLiveRecordingSessionSegment.swift Tests/LiveModelSwitchRecordingCheck.swift -o "$output_dir/switch"
"$output_dir/switch"
swiftc -module-cache-path "$cache_dir" "${common[@]}" "${resume[@]}" Tests/ResumeStoredTranscriptionCheck.swift -o "$output_dir/resume"
"$output_dir/resume"
swiftc -module-cache-path "$cache_dir" "${common[@]}" Tests/StoredTranscriptionCheckpointCheck.swift -o "$output_dir/checkpoint"
"$output_dir/checkpoint"
swiftc -module-cache-path "$cache_dir" "${common[@]}" Tests/TranscriptEditingCheck.swift -o "$output_dir/edit"
"$output_dir/edit"
