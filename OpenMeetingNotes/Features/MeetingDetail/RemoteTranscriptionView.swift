import SwiftUI

struct RemoteTranscriptionView: View {
    let meeting: Meeting
    let providers: () async -> [ProviderConfiguration]
    let prepare: (UUID) async -> PreparedRemoteTranscription?
    let start: (PreparedRemoteTranscription) async -> Bool
    @State private var options: [ProviderConfiguration] = []
    @State private var selected: UUID?
    @State private var prepared: PreparedRemoteTranscription?
    @State private var busy = false
    @State private var message: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Remote transcription").font(.headline)
            if options.isEmpty {
                Text("Add an OpenAI configuration with model gpt-transcribe in Settings to use this option.").font(.caption).foregroundStyle(.secondary)
                Button("Refresh Providers") { Task { await refresh() } }
            } else {
                Picker("Provider", selection: $selected) {
                    Text("Select").tag(nil as UUID?)
                    ForEach(options) { Text($0.name).tag(Optional($0.id)) }
                }
                Button("Review Audio Upload…") {
                    guard let selected else { return }
                    busy = true
                    Task { prepared = await prepare(selected); if prepared == nil { message = "The recording or provider is unavailable. Check for missing or corrupt audio in the selected range." }; busy = false }
                }.disabled(selected == nil || busy || isProcessing || recording)
            }
            if let message { Text(message).foregroundStyle(.orange) }
        }
        .task { await refresh() }
        .sheet(isPresented: Binding(get: { prepared != nil }, set: { if !$0 { prepared = nil } })) {
            if let request = prepared {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Upload audio for transcription?").font(.headline)
                    LabeledContent("Service", value: request.configuration.name + " · OpenAI")
                    LabeledContent("Model", value: request.configuration.model)
                    LabeledContent("Destination", value: (try? ProviderEndpoint.url(request.configuration, path: "audio/transcriptions").absoluteString) ?? request.configuration.baseURL.absoluteString)
                    if let range = request.request.activeRange { Text("Audio scope: active selection \(format(range.start))–\(format(range.end)) of the original recording.") }
                    else { Text("Audio scope: the full original recording.") }
                    Text("Sources: \(sourceNames(request.request.chunks, active: request.request.activeRange))")
                    if !request.languageCodes.isEmpty { Text("Language hints: \(request.languageCodes.joined(separator: ", "))") }
                    Text("Each source is uploaded separately in bounded segments. Audio leaves this Mac and may incur provider charges. Text timing will be approximate; the original audio stays on this Mac.")
                    HStack {
                        Button("Cancel") { prepared = nil }
                        Spacer()
                        Button("Upload Audio and Transcribe") {
                            prepared = nil; busy = true
                            Task { if !(await start(request)) { message = "Upload could not start. Check the API key and recording, then review again." }; busy = false }
                        }
                    }
                }.padding().frame(width: 540)
            }
        }
    }
    private var isProcessing: Bool { meeting.jobs.last.map { $0.state == .queued || $0.state == .running } ?? false }
    private var recording: Bool { meeting.recordingSession?.state == .recording || meeting.recordingSession?.state == .paused }
    private func refresh() async { options = await providers(); if !options.contains(where: { $0.id == selected }) { selected = options.first?.id } }
    private func sourceNames(_ chunks: [TranscriptionAudioChunk], active: AudioRange?) -> String {
        let ids = Set(chunks.filter { chunk in active.map { $0.start < chunk.originalRange.end && $0.end > chunk.originalRange.start } ?? true }.map(\.sourceID))
        return meeting.audio.filter { ids.contains($0.id) }.map { $0.kind == "microphone" ? "Microphone" : $0.kind == "application" ? "Meeting audio" : $0.kind }.joined(separator: ", ")
    }
    private func format(_ value: Double) -> String { String(format: "%.2f s", value) }
}
