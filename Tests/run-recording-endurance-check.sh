#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-endurance-build.XXXXXX")"
trap 'rm -rf "$out"' EXIT
swiftc -module-cache-path "${TMPDIR:-/tmp}/omn-core-swift-cache" OpenMeetingNotes/Domain/*.swift \
    OpenMeetingNotes/Application/{RecordingRecoveryPlan,RecordingPipeline}.swift \
    OpenMeetingNotes/Infrastructure/{LocalMeetingRepository,RecordingChunkWriter,DescriptorCAFWriter,RecordingWriterIngress}.swift \
    Tests/RecordingEnduranceCheck.swift -o "$out/check"
"$out/check"
