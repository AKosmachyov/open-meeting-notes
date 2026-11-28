import Community1Runtime
import Foundation

/// Runs each source and each contiguous five-minute window independently.
/// Speaker embeddings link confident matches across windows of the same source.
/// IDs still do not imply identity across sources or revisions.
actor Community1FileDiarizer: FileDiarizing {
    private let model: DiarizationModelDescriptor
    private let assets: DiarizationModelAssets
    private let repository: LocalMeetingRepository
    private let provenance: DiarizationProvenance

    init(model: DiarizationModelDescriptor, assets: DiarizationModelAssets, repository: LocalMeetingRepository) {
        self.model = model; self.assets = assets; self.repository = repository
        self.provenance = .init(modelID: model.id, modelVersion: model.version, runtimeVersion: model.runtime)
    }
    func capabilities() async -> DiarizationCapabilities {
        .init(supportsOverlap: true, availability: await assets.isInstalled(model) ? .available : .assetsMissing)
    }
    func diarize(_ request: DiarizationRequest) async throws -> DiarizationRevision {
        let use: DiarizationModelAssets.Use
        do { use = try await assets.acquire(model) }
        catch { if Task.isCancelled { throw DiarizationError.cancelled }; throw DiarizationError.assetsMissing }
        do {
            var pieces: [Piece] = []
            for chunk in request.chunks {
                guard let url = try await repository.audioURL(for: chunk.relativePath) else { throw DiarizationError.invalidInput }
                pieces.append(.init(source: chunk.sourceID, url: url, range: chunk.originalRange))
            }
            let worker = Task.detached(priority: .userInitiated) { [provenance] in
                try Self.process(request: request, pieces: pieces, modelDirectory: use.directory, provenance: provenance)
            }
            let revision = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            await assets.release(use)
            return revision
        } catch {
            await assets.release(use)
            if Task.isCancelled || error is CancellationError { throw DiarizationError.cancelled }
            if let error = error as? DiarizationError { throw error }
            throw DiarizationError.failed
        }
    }
    private struct Piece: Sendable { let source: UUID; let url: URL; let range: AudioRange }
    private nonisolated static func process(request: DiarizationRequest, pieces: [Piece], modelDirectory: URL,
                                            provenance: DiarizationProvenance) throws -> DiarizationRevision {
        guard !pieces.isEmpty else { throw DiarizationError.invalidInput }
        let pipeline = try Community1DiarizationPipeline.fromLocal(directory: modelDirectory)
        let ordered = pieces.sorted { $0.source == $1.source ? $0.range.start < $1.range.start : $0.source.uuidString < $1.source.uuidString }
        var samples: [Float] = [], turns: [SpeakerTurn] = []
        var coverage: [AudioRange] = []
        var source: UUID?, start = 0.0, lastEnd = 0.0
        var known: [UUID: [Float]] = [:]
        var knownSource: UUID?
        func flush() throws {
            guard let source, !samples.isEmpty else { coverage.removeAll(keepingCapacity: false); return }
            try Task.checkCancellation()
            let duration = Double(samples.count) / 16_000
            let output = try pipeline.diarize(audio: samples, sampleRate: 16_000, progressHandler: { _, _ in !Task.isCancelled })
            try Task.checkCancellation()
            if knownSource != source { known = [:]; knownSource = source }
            let ids = Community1WindowSpeakers.assign(output.speakerEmbeddings, known: &known)
            for item in output.segments {
                let a = max(0, Double(item.startTime)), b = min(duration, Double(item.endTime))
                guard a.isFinite, b.isFinite, b > a, start + a < lastEnd, item.speakerId >= 0 else { continue }
                guard let speaker = ids[item.speakerId] else { continue }
                // Silence preserves timing across small capture gaps, but a
                // model turn may span that silence. Publish only recorded spans
                // so the store never has to accept speech in missing audio.
                for range in DiarizationTurnCoverage.intersections(
                    .init(start: start + a, end: min(lastEnd, start + b)), coverage: coverage
                ) {
                    turns.append(.init(id: UUID(), sourceID: source, speakerID: speaker, originalRange: range))
                }
            }
            samples.removeAll(keepingCapacity: false)
            coverage.removeAll(keepingCapacity: false)
        }
        for piece in ordered {
            try Task.checkCancellation()
            guard piece.range.start.isFinite, piece.range.end.isFinite, piece.range.start >= 0, piece.range.end > piece.range.start else { throw DiarizationError.invalidInput }
            let active = request.activeRange ?? piece.range
            guard active.start.isFinite, active.end.isFinite, active.start >= 0, active.end >= active.start else { throw DiarizationError.invalidInput }
            var cursor = max(piece.range.start, active.start); let end = min(piece.range.end, active.end)
            guard end > cursor else { continue }
            if let existing = source, existing != piece.source || abs(cursor - lastEnd) > 0.000_125 {
                if existing == piece.source && cursor < lastEnd - 0.000_125 { throw DiarizationError.invalidInput }
                let gap = cursor - lastEnd
                if existing == piece.source && gap > 0 && gap <= 0.1 {
                    // Capture can leave a few milliseconds between chunks. Preserve
                    // the timeline without restarting the speaker model each time.
                    let silence = Int((gap * 16_000).rounded())
                    if samples.count + silence >= 300 * 16_000 { try flush() }
                    if !samples.isEmpty { samples += [Float](repeating: 0, count: silence) }
                    lastEnd = cursor
                } else {
                    try flush(); source = nil; known = [:]; knownSource = nil
                }
            }
            // Source and time are assigned anew after a gap or completed window.
            while cursor < end {
                if samples.isEmpty { source = piece.source; start = cursor }
                let capacity = 300.0 - Double(samples.count) / 16_000
                guard capacity > 0 else { throw DiarizationError.invalidInput }
                let next = min(end, cursor + capacity, cursor + 30)
                guard next > cursor else { throw DiarizationError.invalidInput }
                let part = AudioRange(start: cursor, end: next)
                samples += try LocalModelAudioReader.read(url: piece.url, originalRange: piece.range, range: part)
                if let last = coverage.last, part.start <= last.end {
                    coverage[coverage.count - 1] = .init(start: last.start, end: max(last.end, part.end))
                } else { coverage.append(part) }
                lastEnd = next; cursor = next
                if samples.count >= 300 * 16_000 { try flush() }
            }
        }
        try flush()
        return .init(id: UUID(), sourceAudioRevisionID: request.inputRevisionID, originalRange: request.activeRange, provenance: provenance, turns: turns)
    }
}

/// A match must be close and unambiguous in both directions. Never merge two
/// speakers from the same window, and keep uncertain matches separate.
nonisolated enum Community1WindowSpeakers {
    static func assign(_ embeddings: [[Float]], known: inout [UUID: [Float]]) -> [Int: UUID] {
        func distance(_ a: [Float], _ b: [Float]) -> Double? {
            guard !a.isEmpty, a.count == b.count, a.allSatisfy(\.isFinite), b.allSatisfy(\.isFinite) else { return nil }
            let aa = a.reduce(0.0) { $0 + Double($1) * Double($1) }
            let bb = b.reduce(0.0) { $0 + Double($1) * Double($1) }
            guard aa > 0, bb > 0 else { return nil }
            let dot = zip(a, b).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
            return sqrt(max(0, 2 - 2 * dot / sqrt(aa * bb)))
        }
        let prior = known
        let candidates = embeddings.map { vector in
            prior.compactMap { id, other -> (UUID, Double)? in distance(vector, other).map { (id, $0) } }.sorted { $0.1 < $1.1 }
        }
        var result: [Int: UUID] = [:]
        for index in embeddings.indices {
            let options = candidates[index]
            if let best = options.first, best.1 < 0.5,
               (options.count < 2 || options[1].1 - best.1 >= 0.1),
               !candidates.indices.contains(where: { other in
                   other != index && candidates[other].first?.0 == best.0 && (candidates[other].first?.1 ?? .infinity) <= best.1 + 0.1
               }) {
                result[index] = best.0
            } else { result[index] = UUID() }
        }
        for (index, id) in result { known[id] = embeddings[index] }
        return result
    }
}
