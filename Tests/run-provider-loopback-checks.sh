#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d "${TMPDIR:-/tmp}/omn-provider-loopback.XXXXXX")"
server_pid=''
cleanup() { if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi; rm -rf "$out"; }
trap cleanup EXIT
python3 Tests/provider-loopback-server.py "$out/port" "$out" &
server_pid=$!
for ((i=0; i<100; i++)); do
    [[ -s "$out/port" ]] && break
    if ! kill -0 "$server_pid" 2>/dev/null; then echo 'Loopback server exited.' >&2; exit 1; fi
    sleep 0.1
done
[[ -s "$out/port" ]] || { echo 'Loopback server did not start.' >&2; exit 1; }
port="$(cat "$out/port")"
cache="${TMPDIR:-/tmp}/omn-provider-swift-cache"
domain=(OpenMeetingNotes/Domain/{Meeting,RecordingAudio,Transcription,Diarization,SpeakerCorrections,SpeakerIdentity,AudioSelection,AudioImport,AudioExport,SeriesRecurrence,LanguagePreferences,ActiveAudioTimeline,TranscriptImport,TranscriptExport,LiveTranscript,ProviderConfiguration,NoteGeneration,NoteValidation}.swift)
swiftc -module-cache-path "$cache" "${domain[@]}" OpenMeetingNotes/Application/ProviderConnectionTesting.swift OpenMeetingNotes/Infrastructure/URLSessionProviderConnectionTester.swift Tests/ProviderConnectionCheck.swift -o "$out/connection"
"$out/connection" "$port" "$out"
swiftc -module-cache-path "$cache" "${domain[@]}" OpenMeetingNotes/Infrastructure/ProviderNoteAdapters.swift OpenMeetingNotes/Infrastructure/SafeProviderHTTPClient.swift Tests/SafeProviderHTTPClientCheck.swift -o "$out/http"
"$out/http" "$port" "$out"
echo 'Provider loopback checks passed.'
