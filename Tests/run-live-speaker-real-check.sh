#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -ne 3 ]]; then
    echo "Usage: $0 <verified-object-directory> <16k-mono-synthetic-speech> <build-products-directory>" >&2
    exit 2
fi
objects="$1"
audio="$2"
products="$3"
module_map="$products/../../Intermediates.noindex/GeneratedModuleMaps/Community1CoreMLBridge.modulemap"
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-live-speaker-real.XXXXXX")"
trap 'rm -rf "$out"' EXIT
swiftc -module-cache-path "${TMPDIR:-/tmp}/omn-speaker-real-swift-cache" -I "$products" \
    -Xcc "-fmodule-map-file=$module_map" \
    OpenMeetingNotes/Domain/*.swift OpenMeetingNotes/Application/{ModelAssetService,DiarizationModelAssets}.swift \
    OpenMeetingNotes/Infrastructure/{Community1LiveSpeakerAnalyzer,LiveSpeakerAudioConverter}.swift \
    Tests/LiveSpeakerRealModelCheck.swift "$products/Community1Runtime.o" \
    "$products/Community1CoreMLBridge.o" -o "$out/check"
"$out/check" OpenMeetingNotes/Resources/model-catalog.json "$objects" "$audio"
