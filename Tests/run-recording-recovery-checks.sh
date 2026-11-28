#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-recovery-build.XXXXXX")"
trap 'rm -rf "$out"' EXIT
common=(OpenMeetingNotes/Domain/*.swift
    OpenMeetingNotes/Application/{RecordingRecoveryPlan,RecordingPreparationError,RecordingPipeline}.swift
    OpenMeetingNotes/Infrastructure/{LocalMeetingRepository,RecordingChunkWriter,DescriptorCAFWriter,RecordingWriterIngress,RecordingOwnershipLease,MacRecoveryAudioValidator,RecordingRecoveryService,RecordingStartup,ImportAudioStaging}.swift)
for check in RecordingStartupRecoveryCheck RecordingFinalizationCrashCheck; do
    swiftc -module-cache-path "${TMPDIR:-/tmp}/omn-core-swift-cache" "${common[@]}" "Tests/$check.swift" -o "$out/$check"
    "$out/$check"
done
