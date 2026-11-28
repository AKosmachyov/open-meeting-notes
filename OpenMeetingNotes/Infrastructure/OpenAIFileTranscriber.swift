import Foundation

/// Source-local bounded windows. Remote text is never presented as precisely
/// timed, and partial results are returned only after every upload succeeds.
actor OpenAIFileTranscriber: FileTranscribing {
    private let configuration: ProviderConfiguration
    private let secret: String
    private let repository: LocalMeetingRepository
    private let client: any ProviderHTTPClient
    init(configuration: ProviderConfiguration, secret: String, repository: LocalMeetingRepository, client: any ProviderHTTPClient) {
        self.configuration = configuration; self.secret = secret; self.repository = repository; self.client = client
    }
    func capabilities() async -> TranscriptionCapabilities {
        .init(modes: [.file], supportsDiarization: false, languages: .unknown, languageRestriction: .hintOnly,
              worksOffline: false, checkpoint: .none, availability: (try? OpenAITranscriptionContract.endpoint(configuration)) == nil || secret.isEmpty ? .unavailable : .available)
    }
    func transcribe(_ request: FileTranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) async -> Void) async throws -> TranscriptionOutput {
        guard !request.chunks.isEmpty else { throw TranscriptionError.invalidInput }
        guard !request.options.requireLanguageRestriction else { throw TranscriptionError.languageRestrictionUnsupported }
        let hints = try OpenAITranscriptionContract.languageCodes(request.options.languageHints)
        let ordered = request.chunks.sorted { $0.sourceID == $1.sourceID ? $0.originalRange.start < $1.originalRange.start : $0.sourceID.uuidString < $1.sourceID.uuidString }
        var total = 0.0
        for chunk in ordered {
            let range = chunk.originalRange, active = request.activeRange ?? range
            guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end > range.start,
                  active.start.isFinite, active.end.isFinite, active.start >= 0, active.end >= active.start else { throw TranscriptionError.invalidInput }
            total += max(0, min(range.end, active.end) - max(range.start, active.start))
        }
        guard total > 0 else { throw TranscriptionError.invalidInput }
        var output: [TimedTranscriptSegment] = [], samples: [Float] = []
        var source: UUID?, windowStart = 0.0, previousEnd = 0.0, completed = 0.0
        func flush() async throws {
            guard let source, !samples.isEmpty else { return }
            try Task.checkCancellation()
            let wav = try Self.wav(samples)
            let network = try OpenAITranscriptionContract.request(configuration: configuration, secret: secret, wav: wav,
                languages: hints, boundary: "OMN-\(UUID().uuidString)")
            let response: ProviderHTTPResponse
            do { response = try await client.send(network, maxResponseBytes: 2_000_000) }
            catch NoteGenerationError.cancelled { throw TranscriptionError.cancelled }
            catch { if Task.isCancelled { throw TranscriptionError.cancelled }; throw TranscriptionError.failed }
            let text = try OpenAITranscriptionContract.response(response).trimmingCharacters(in: .whitespacesAndNewlines)
            try Task.checkCancellation()
            if !text.isEmpty {
                output.append(.init(id: UUID(), text: text, originalRange: .init(start: windowStart, end: previousEnd),
                                    language: nil, sourceID: source, isTimingUncertain: true))
            }
            completed += previousEnd - windowStart
            await progress(.init(fraction: min(1, completed / total), processedOriginalTime: previousEnd))
            samples.removeAll(keepingCapacity: false)
        }
        for chunk in ordered {
            try Task.checkCancellation()
            let active = request.activeRange ?? chunk.originalRange
            var cursor = max(chunk.originalRange.start, active.start), end = min(chunk.originalRange.end, active.end)
            guard end > cursor else { continue }
            if let existing = source, existing != chunk.sourceID || abs(cursor - previousEnd) > 0.000_125 {
                if existing == chunk.sourceID && cursor < previousEnd - 0.000_125 { throw TranscriptionError.invalidInput }
                try await flush(); source = nil
            }
            guard let url = try await repository.audioURL(for: chunk.relativePath) else { throw TranscriptionError.invalidInput }
            while cursor < end {
                if samples.isEmpty { source = chunk.sourceID; windowStart = cursor }
                let capacity = 300.0 - Double(samples.count) / 16_000
                guard capacity > 0 else { throw TranscriptionError.invalidInput }
                let next = min(end, cursor + capacity, cursor + 30)
                guard next > cursor else { throw TranscriptionError.invalidInput }
                samples += try LocalModelAudioReader.read(url: url, originalRange: chunk.originalRange, range: .init(start: cursor, end: next))
                previousEnd = next; cursor = next
                let limit = 300 * 16_000
                if samples.count > limit {
                    let overflow = Array(samples.dropFirst(limit))
                    samples.removeLast(overflow.count)
                    previousEnd = max(windowStart, next - Double(overflow.count) / 16_000)
                    try await flush()
                    source = chunk.sourceID; windowStart = previousEnd; previousEnd = next; samples = overflow
                } else if samples.count == limit { try await flush() }
            }
        }
        try await flush()
        output.sort { ($0.originalRange?.start ?? .infinity) < ($1.originalRange?.start ?? .infinity) }
        await progress(.init(fraction: 1, processedOriginalTime: nil))
        return .init(inputRevisionID: request.inputRevisionID, segments: output)
    }
    nonisolated static func wav(_ samples: [Float]) throws -> Data {
        guard !samples.isEmpty, samples.count <= 300 * 16_000, samples.allSatisfy(\.isFinite) else { throw TranscriptionError.invalidInput }
        let peak = samples.reduce(Float.zero) { max($0, abs($1)) }, gain: Float = peak > 1 ? 1 / peak : 1
        let size = samples.count * 2
        var data = Data(count: 44 + size)
        data.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            func string(_ value: String, _ offset: Int) { for (i, byte) in value.utf8.enumerated() { p[offset + i] = byte } }
            func u16(_ value: UInt16, _ offset: Int) { p[offset] = UInt8(value & 255); p[offset + 1] = UInt8(value >> 8) }
            func u32(_ value: UInt32, _ offset: Int) { for i in 0..<4 { p[offset + i] = UInt8((value >> (8 * i)) & 255) } }
            string("RIFF", 0); u32(UInt32(36 + size), 4); string("WAVEfmt ", 8); u32(16, 16); u16(1, 20); u16(1, 22)
            u32(16_000, 24); u32(32_000, 28); u16(2, 32); u16(16, 34); string("data", 36); u32(UInt32(size), 40)
            for (i, sample) in samples.enumerated() {
                let value = Int16((max(-1, min(1, sample * gain)) * 32767).rounded())
                u16(UInt16(bitPattern: value), 44 + i * 2)
            }
        }
        return data
    }
}
