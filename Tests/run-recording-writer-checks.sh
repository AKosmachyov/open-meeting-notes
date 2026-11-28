#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-writer-build.XXXXXX")"
trap 'rm -rf "$out"' EXIT
common=(OpenMeetingNotes/Domain/*.swift
    OpenMeetingNotes/Application/{RecordingRecoveryPlan,RecordingPipeline}.swift
    OpenMeetingNotes/Infrastructure/{LocalMeetingRepository,RecordingChunkWriter,DescriptorCAFWriter,RecordingWriterIngress,RecordingAudioRouter}.swift)
for check in RecordingChunkWriterCheck RecordingWriterBackpressureCheck; do
    swiftc -module-cache-path "${TMPDIR:-/tmp}/omn-core-swift-cache" "${common[@]}" "Tests/$check.swift" -o "$out/$check"
    "$out/$check"
done
