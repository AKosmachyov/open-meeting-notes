import Foundation
import Synchronization

private final class RecordingIngressFailureFlag: Sendable {
    let failed = Atomic<Bool>(false)
}
private final class RecordingIngressHealth: Sendable {
    let failure = RecordingIngressFailureFlag()
    let failurePointTask = Mutex<Task<Void, Error>?>(nil)
}

/// One source, one serial writer task. Offers never await disk or a processing
/// consumer. Buffering is bounded; callers must report each rejected interval.
/// Timestamp gaps, including the tail at stop, are committed by the writer.
final class RecordingWriterIngress: RecordingIngressFinishing, @unchecked Sendable {
    enum Offer: Equatable { case accepted, dropped(AudioHandoffGap), invalid, wrongSource, closed }
    private let continuation: AsyncStream<RecordingAudioBlock>.Continuation
    private let sourceID: UUID
    private let writer: RecordingChunkWriter
    private let drainTask: Task<Void, Error>
    private struct QueueState: Sendable {
        var blocks = 0
        var seconds = 0.0
        var bytes = 0
        var peakSeconds = 0.0
        var peakBytes = 0
        var droppedBlocks = 0
        var closed = false
    }
    struct Diagnostics: Sendable {
        let bufferedSeconds: Double
        let bufferedBytes: Int
        let peakBufferedSeconds: Double
        let peakBufferedBytes: Int
        let droppedBlocks: Int
    }
    private final class QueueHealth: Sendable {
        let value = Mutex(QueueState())
    }
    private let queue = QueueHealth()
    private let capacity: Int
    private let maxBufferedSeconds: Double
    private let maxBufferedBytes: Int
    private let health: RecordingIngressHealth

    init(writer: RecordingChunkWriter, sourceID: UUID, capacity: Int = 8192,
         maxBufferedSeconds: Double = 30, maxBufferedBytes: Int = 32 * 1024 * 1024,
         cutoffOnSourceFailure: Bool = false) {
        precondition(capacity > 0 && maxBufferedSeconds.isFinite && maxBufferedSeconds > 0 && maxBufferedBytes > 0)
        self.capacity = capacity
        self.maxBufferedSeconds = maxBufferedSeconds
        self.maxBufferedBytes = maxBufferedBytes
        self.writer = writer
        let health = RecordingIngressHealth()
        self.health = health
        self.sourceID = sourceID
        // Account duration and bytes before yielding. The stream itself never
        // drops behind the accounting lock; both limits apply to queued PCM.
        let pair = AsyncStream.makeStream(of: RecordingAudioBlock.self, bufferingPolicy: .unbounded)
        let queue = self.queue
        continuation = pair.continuation
        drainTask = Task.detached(priority: .userInitiated) {
            do {
                for await block in pair.stream {
                    queue.value.withLock {
                        $0.blocks -= 1
                        $0.seconds = max(0, $0.seconds - Double(block.frameCount) / block.sampleRate)
                        $0.bytes -= block.samples.count
                    }
                    let cutoff = cutoffOnSourceFailure ? writer.failureMarker.firstFailure() : nil
                    if let retained = Self.retainBeforeCutoff(block, cutoff: cutoff) { try await writer.append(retained) }
                }
            } catch {
                health.failure.failed.store(true, ordering: .releasing)
                queue.value.withLock { $0.closed = true }
                pair.continuation.finish()
                throw error
            }
        }
    }

    /// Executed on the writer task, never the audio callback. Buffered samples
    /// after the observed source cutoff are discarded, including a partial block.
    private nonisolated static func retainBeforeCutoff(_ block: RecordingAudioBlock, cutoff: Double?) -> RecordingAudioBlock? {
        guard let cutoff else { return block }
        guard cutoff > block.start else { return nil }
        if cutoff >= block.end { return block }
        let frames = max(0, min(block.frameCount, Int(((cutoff - block.start) * block.sampleRate).rounded(.down))))
        guard frames > 0 else { return nil }
        let bytes = frames * Int(block.channels) * MemoryLayout<Float>.size
        return RecordingAudioBlock(sourceID: block.sourceID, start: block.start, sampleRate: block.sampleRate,
                                   channels: block.channels, samples: Data(block.samples.prefix(bytes)))
    }

    nonisolated func offer(_ block: RecordingAudioBlock) -> Offer {
        guard block.isValid else { return .invalid }
        guard block.sourceID == sourceID else { return .wrongSource }
        return queue.value.withLock { state in
            guard !state.closed else { return .closed }
            let seconds = Double(block.frameCount) / block.sampleRate
            guard state.blocks < capacity,
                  seconds <= maxBufferedSeconds - state.seconds + 1e-9,
                  block.samples.count <= maxBufferedBytes - state.bytes else {
                state.droppedBlocks += 1
                writer.recordOverload(block)
                return .dropped(AudioHandoffGap(sourceID: block.sourceID,
                                                range: AudioRange(start: block.start, end: block.end)))
            }
            switch continuation.yield(block) {
            case .enqueued:
                state.blocks += 1
                state.seconds += seconds
                state.bytes += block.samples.count
                state.peakSeconds = max(state.peakSeconds, state.seconds)
                state.peakBytes = max(state.peakBytes, state.bytes)
                return .accepted
            case .terminated, .dropped:
                state.closed = true
                return .closed
            @unknown default:
                state.closed = true
                return .closed
            }
        }
    }

    nonisolated func diagnostics() -> Diagnostics {
        queue.value.withLock {
            Diagnostics(bufferedSeconds: $0.seconds, bufferedBytes: $0.bytes,
                        peakBufferedSeconds: $0.peakSeconds, peakBufferedBytes: $0.peakBytes,
                        droppedBlocks: $0.droppedBlocks)
        }
    }

    nonisolated var sourceFailureMarker: RecordingSourceFailureMarker { writer.failureMarker }

    nonisolated func markSourceFailure(at start: Double) {
        guard start.isFinite, start >= 0 else { return }
        writer.failureMarker.mark(at: start)
        // This is invoked by a control/notification callback, not the audio IO
        // callback. Retain the one task so stop can observe its completion.
        let writer = self.writer, health = self.health, failure = self.health.failure
        health.failurePointTask.withLock { stored in
            guard stored == nil else { return }
            stored = Task.detached(priority: .userInitiated) {
                do { try await writer.persistSourceFailurePoint(at: start) }
                catch { failure.failed.store(true, ordering: .releasing); throw error }
            }
        }
    }

    func writerHasFailed() async -> Bool {
        if health.failure.failed.load(ordering: .acquiring) { return true }
        if await writer.hasFailed() {
            queue.value.withLock { $0.closed = true }
            continuation.finish()
            return true
        }
        return false
    }

    /// Stop producers before calling finish, then supply the source's final
    /// session-relative timestamp. A failed drain is surfaced to the caller.
    func finish(at end: Double) async throws { try await finish(at: end, sourceFailureFrom: nil) }

    func finish(at end: Double, sourceFailureFrom start: Double?) async throws {
        queue.value.withLock { $0.closed = true }
        continuation.finish()
        do {
            try await drainTask.value
            let pointTask = health.failurePointTask.withLock { $0 }
            var pointFailure: (any Error)?
            if let pointTask {
                do { try await pointTask.value } catch { pointFailure = error }
            }
            // Even if the event point failed, attempt to finalize accepted
            // audio and its interval before surfacing the storage failure.
            try await writer.finish(at: end, sourceFailureFrom: start)
            if let pointFailure { throw pointFailure }
        } catch {
            health.failure.failed.store(true, ordering: .releasing)
            // A drain failure must not outlive stop via queued finalizers or
            // the independent source-failure persistence task.
            _ = await health.failurePointTask.withLock { $0 }?.result
            _ = try? await writer.waitForFinalization()
            throw error
        }
    }
}
