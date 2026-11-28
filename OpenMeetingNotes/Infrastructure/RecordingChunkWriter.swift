import Foundation
import Synchronization

/// Disk-only writer. Never call it synchronously from a device callback: capture
/// must use a bounded ingress, with rejected intervals recorded as explicit gaps.
actor RecordingChunkWriter {
    /// Ownership transfers once from the writer to its ordered finalization task.
    /// The writer never accesses the descriptor after enqueuing this envelope.
    private final class SealedFile: @unchecked Sendable {
        let file: DescriptorCAFWriter
        init(_ file: DescriptorCAFWriter) { self.file = file }
    }
    private struct FinalizationState: Sendable {
        var pending = 0
        var peakPending = 0
        var error: (any Error)?
        var maxCommitSeconds = 0.0
    }
    struct Diagnostics: Sendable {
        let pendingChunks: Int
        let peakPendingChunks: Int
        let maxCommitSeconds: Double
    }
    private final class FinalizationHealth: Sendable {
        let value = Mutex(FinalizationState())
    }
    private let finalization = FinalizationHealth()
    private var finalizationTail: Task<Void, Error>?
    private let maxPendingChunks: Int

    enum WriterError: Error { case invalidBlock, wrongSource, overlappingAudio, failed, busy, closed, unsafeDirectory, finalizationOverload }
    private struct OpenChunk {
        let id: UUID
        let relativePath: String
        let start: Double
        let sampleRate: Double
        let channels: UInt32
        var end: Double
        var file: DescriptorCAFWriter?
    }

    private let root: URL
    private let meetingID: UUID
    private let revisionID: UUID
    private let sourceID: UUID
    private let sourceKind: String
    private let maxChunkSeconds: Double
    private let committer: any RecordingChunkCommitting
    nonisolated let failureMarker = RecordingSourceFailureMarker()
    // Bounded cause telemetry, separate from the exact gaps derived from PCM.
    // Until the writer catches up, retain the span containing rejected blocks.
    private let overload = Mutex<AudioRange?>(nil)
    private var current: OpenChunk?
    // Each resumed writer starts at the previous end of this source.
    private var lastEnd: Double?
    // Compare consecutive device timestamps, so small clock drift does not
    // accumulate into an apparent packet overlap on the normalized timeline.
    private var lastRawEnd: Double?
    private var pendingGaps: [AudioGap] = []
    private var failureRecordedThrough: Double?
    private var failed = false
    private var closed = false
    private var busy = false

    init(root: URL, meetingID: UUID, revisionID: UUID, sourceID: UUID, sourceKind: String,
         maxChunkSeconds: Double = 60, initialTime: Double = 0, maxPendingChunks: Int = 4, committer: any RecordingChunkCommitting) {
        precondition(maxChunkSeconds > 0 && maxChunkSeconds.isFinite && initialTime.isFinite && initialTime >= 0)
        precondition(maxPendingChunks > 0)
        self.maxPendingChunks = maxPendingChunks
        self.root = root.standardizedFileURL
        self.meetingID = meetingID
        self.revisionID = revisionID
        self.sourceID = sourceID
        self.sourceKind = sourceKind
        self.maxChunkSeconds = maxChunkSeconds
        self.lastEnd = initialTime
        self.lastRawEnd = initialTime
        self.committer = committer
    }

    func append(_ block: RecordingAudioBlock) async throws {
        guard !failed else { throw WriterError.failed }
        if let error = finalization.value.withLock({ $0.error }) { throw error }
        guard !closed else { throw WriterError.closed }
        guard !busy else { throw WriterError.busy }
        busy = true
        defer { busy = false }
        guard block.sourceID == sourceID else { throw WriterError.wrongSource }
        guard block.isValid else { throw WriterError.invalidBlock }
        do {
            var normalizedStart = block.start
            if let end = lastEnd, let rawEnd = lastRawEnd {
                let delta = block.start - rawEnd
                // Timestamp conversion can jitter by a sample even for adjacent
                // buffers. Reject larger overlaps, preserve larger missing spans.
                let tolerance = 2.0 / block.sampleRate
                guard delta >= -tolerance else { throw WriterError.overlappingAudio }
                normalizedStart = end + (delta > tolerance ? delta : 0)
                if delta > tolerance {
                    try finishChunk()
                    pendingGaps.append(AudioGap(id: UUID(), sourceID: sourceID,
                                                range: AudioRange(start: end, end: normalizedStart), reason: missingReason(from: end, through: normalizedStart)))
                }
            }
            if let chunk = current, chunk.sampleRate != block.sampleRate || chunk.channels != block.channels {
                try finishChunk()
            }
            if current == nil { current = try openChunk(for: block, start: normalizedStart) }
            guard let file = current?.file else { throw WriterError.failed }
            try file.write(block.samples, frames: block.frameCount)
            let end = normalizedStart + Double(block.frameCount) / block.sampleRate
            current?.end = end
            lastEnd = end
            lastRawEnd = block.end
            if let chunk = current, chunk.end - chunk.start >= maxChunkSeconds { try finishChunk() }
        } catch {
            failed = true
            current?.file = nil
            throw error
        }
    }

    /// The end is expressed on the same calibrated original timeline as the blocks.
    /// It allows a final dropped or absent interval to be persisted even without a
    /// subsequent packet. A caller must obtain it from the capture session clock.
    func finish(at recordingEnd: Double? = nil, sourceFailureFrom failureStart: Double? = nil) async throws {
        // Even after an append failure, all previously sealed files must finish
        // before stop releases the recording lease or starts recovery.
        if failed {
            try await waitForFinalization()
            throw WriterError.failed
        }
        guard !closed else { return }
        guard !busy else { throw WriterError.busy }
        if let recordingEnd {
            guard recordingEnd.isFinite, recordingEnd >= 0,
                  recordingEnd >= (lastEnd ?? 0) - 0.000001 else { throw WriterError.invalidBlock }
        }
        if let failureStart {
            guard let end = recordingEnd, failureStart.isFinite, failureStart >= 0, failureStart <= end else { throw WriterError.invalidBlock }
        }
        if let failureStart { failureMarker.mark(at: failureStart) }
        busy = true
        defer { busy = false }
        do {
            // At stop there is no producer to block. Free a finalization slot
            // before sealing the tail, then wait for its durable commit too.
            try await waitForFinalization()
            try finishChunk()
            try await waitForFinalization()
            var finalGaps = pendingGaps
            if let end = recordingEnd, let lastEnd, end > lastEnd + 0.000001 {
                finalGaps.append(AudioGap(id: UUID(), sourceID: sourceID,
                                          range: AudioRange(start: lastEnd, end: end), reason: missingReason(from: lastEnd, through: end)))
            }
            if let end = recordingEnd, let gap = sourceFailureGap(through: end) {
                finalGaps.append(gap)
            }
            if !finalGaps.isEmpty {
                try await committer.appendRecordingGaps(meetingID: meetingID, revisionID: revisionID,
                                                        sourceID: sourceID, sourceKind: sourceKind, gaps: finalGaps)
                pendingGaps.removeAll()
                if let end = recordingEnd, failureMarker.firstFailure() != nil { failureRecordedThrough = end }
            }
            closed = true
        } catch { failed = true; throw error }
    }

    private func openChunk(for block: RecordingAudioBlock, start: Double) throws -> OpenChunk {
        let id = UUID()
        let relativePath = "\(meetingID.uuidString)/\(sourceID.uuidString)/\(id.uuidString).caf"
        do {
            let file = try DescriptorCAFWriter(root: root, meetingID: meetingID, sourceID: sourceID,
                                               chunkID: id, sampleRate: block.sampleRate, channels: block.channels)
            return OpenChunk(id: id, relativePath: relativePath, start: start,
                             sampleRate: block.sampleRate, channels: block.channels, end: start, file: file)
        } catch DescriptorCAFWriter.FileError.unsafeDirectory {
            throw WriterError.unsafeDirectory
        }
    }

    /// A zero-length sourceFailure marks the observed start, not a duration.
    /// It allows recovery to know the source became uncertain even if no more
    /// audio arrives and the process terminates before normal stop.
    func persistSourceFailurePoint(at start: Double) async throws {
        guard start.isFinite, start >= 0 else { throw WriterError.invalidBlock }
        let point = AudioGap(id: UUID(), sourceID: sourceID,
                             range: AudioRange(start: start, end: start), reason: .sourceFailure)
        try await committer.appendRecordingGaps(meetingID: meetingID, revisionID: revisionID,
                                                 sourceID: sourceID, sourceKind: sourceKind, gaps: [point])
    }

    /// Each sealed chunk reserves failure coverage in commit order. The gap can
    /// overlap audio because only part of the selected group may have vanished.
    private func sourceFailureGap(through end: Double) -> AudioGap? {
        guard let first = failureMarker.firstFailure() else { return nil }
        let start = max(first, failureRecordedThrough ?? first)
        guard end > start + 0.000001 else { return nil }
        return AudioGap(id: UUID(), sourceID: sourceID,
                        range: AudioRange(start: start, end: end), reason: .sourceFailure)
    }

    nonisolated func recordOverload(_ block: RecordingAudioBlock) {
        overload.withLock {
            $0 = AudioRange(start: min($0?.start ?? block.start, block.start),
                            end: max($0?.end ?? block.end, block.end))
        }
    }

    private func missingReason(from start: Double, through end: Double) -> AudioGap.Reason {
        overload.withLock { span in
            guard let value = span else { return .missingInput }
            let intersects = value.start < end && value.end > start
            if value.end <= end + 0.000001 { span = nil }
            else if intersects { span = AudioRange(start: end, end: value.end) }
            return intersects ? .writerOverload : .missingInput
        }
    }

    func hasFailed() -> Bool {
        failed || finalization.value.withLock { $0.error != nil }
    }

    nonisolated func diagnostics() -> Diagnostics {
        finalization.value.withLock {
            Diagnostics(pendingChunks: $0.pending, peakPendingChunks: $0.peakPending,
                        maxCommitSeconds: $0.maxCommitSeconds)
        }
    }

    /// Also used on ingress failure: do not leave background commits running
    /// after the session has reported that its writer is stopped.
    func waitForFinalization() async throws {
        try await finalizationTail?.value
    }

    private func finishChunk() throws {
        guard let chunk = current else { return }
        guard let file = chunk.file else { throw WriterError.failed }
        try finalization.value.withLock { state in
            if let error = state.error { throw error }
            guard state.pending < maxPendingChunks else { throw WriterError.finalizationOverload }
            state.pending += 1
            state.peakPending = max(state.peakPending, state.pending)
        }
        let record = AudioChunk(id: chunk.id, relativePath: chunk.relativePath,
                                originalRange: AudioRange(start: chunk.start, end: chunk.end))
        let sourceGap = sourceFailureGap(through: chunk.end)
        let gaps = pendingGaps + (sourceGap.map { [$0] } ?? [])
        let sealed = SealedFile(file)
        let previous = finalizationTail
        let committer = self.committer, meetingID = self.meetingID, revisionID = self.revisionID
        let sourceID = self.sourceID, sourceKind = self.sourceKind, state = finalization
        current = nil
        pendingGaps.removeAll()
        if sourceGap != nil { failureRecordedThrough = chunk.end }
        finalizationTail = Task.detached(priority: .userInitiated) {
            defer { state.value.withLock { $0.pending -= 1 } }
            do {
                // One pending metadata record per source; never prepare the
                // next chunk until its predecessor has fully committed.
                try await previous?.value
                let clock = ContinuousClock()
                let began = clock.now
                defer {
                    let elapsed = began.duration(to: clock.now).components
                    let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                    state.value.withLock { $0.maxCommitSeconds = max($0.maxCommitSeconds, seconds) }
                }
                try await committer.prepareRecordingChunk(meetingID: meetingID, revisionID: revisionID,
                    pending: PendingRecordingChunk(sourceID: sourceID, sourceKind: sourceKind, chunk: record, gaps: gaps))
                try sealed.file.finalize()
                try await committer.appendRecordingChunk(meetingID: meetingID, revisionID: revisionID,
                    sourceID: sourceID, sourceKind: sourceKind, chunk: record, gaps: gaps)
            } catch {
                state.value.withLock { if $0.error == nil { $0.error = error } }
                throw error
            }
        }
    }
}
