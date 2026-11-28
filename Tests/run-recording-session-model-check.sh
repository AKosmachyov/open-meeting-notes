#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-recording-model.XXXXXX")"
trap 'rm -rf "$out"' EXIT
cache="${TMPDIR:-/tmp}/omn-recording-model-swift-cache"
swiftc -module-cache-path "$cache" OpenMeetingNotes/Domain/*.swift \
    OpenMeetingNotes/Application/{RecordingRecoveryPlan,RecordingPreparationError,RecordingPipeline,RecordingSessionCoordinator,LiveTranscriptionCoordinator,LiveSourceSwitchboard,LiveSessionRegistry,SleepAcknowledgementTracker,LoadMeetingHistory}.swift \
    OpenMeetingNotes/Infrastructure/{LocalMeetingRepository,LiveTranscriptSidecarStore,RecordingChunkWriter,DescriptorCAFWriter,RecordingWriterIngress,RecordingAudioRouter,MacRecordingLifecycle,MacSleepAcknowledgement}.swift \
    OpenMeetingNotes/Features/Recording/{CoalescingLevelDelivery,CaptureSourcesModel,RecordingSessionModel}.swift \
    Tests/RecordingSessionModelCheck.swift -o "$out/recording-model"
"$out/recording-model"
