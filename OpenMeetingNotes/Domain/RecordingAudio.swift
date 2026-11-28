import Foundation
import Synchronization

/// Interleaved native-endian Float32 PCM on a common original-recording timeline.
/// Capture adapters own conversion and timestamp calibration; this type does not
/// imply that two device clocks are synchronized.
struct RecordingAudioBlock: Sendable, Equatable {
    let sourceID: UUID
    let start: TimeInterval
    let sampleRate: Double
    let channels: UInt32
    let samples: Data

    nonisolated var frameCount: Int {
        guard channels > 0 else { return 0 }
        return samples.count / (Int(channels) * MemoryLayout<Float>.size)
    }
    nonisolated var end: TimeInterval { start + Double(frameCount) / sampleRate }
    nonisolated var isValid: Bool {
        guard start.isFinite, start >= 0, sampleRate.isFinite, (8_000...192_000).contains(sampleRate),
              (1...8).contains(channels), !samples.isEmpty,
              samples.count % (Int(channels) * MemoryLayout<Float>.size) == 0,
              frameCount <= Int(sampleRate * 2) else { return false }
        return end.isFinite
    }
}

nonisolated struct AudioGap: Codable, Equatable, Identifiable, Sendable {
    enum Reason: String, Codable, Sendable { case missingInput, writerOverload, sourceFailure }
    let id: UUID
    let sourceID: UUID
    let range: AudioRange
    let reason: Reason
}

struct AudioHandoffGap: Equatable, Sendable {
    let sourceID: UUID
    let range: AudioRange
}

private final class AudioConsumerTelemetry: Sendable {
    let latestEnd = Atomic<UInt64>(0)
    let dropped = Atomic<UInt64>(0)
    nonisolated func observe(end: Double) {
        let desired = end.bitPattern
        var current = latestEnd.load(ordering: .relaxed)
        while desired > current {
            let result = latestEnd.compareExchange(expected: current, desired: desired, ordering: .relaxed)
            if result.exchanged { return }
            current = result.original
        }
    }
}

/// Consumer-only handoff; dropped work is reported to the caller and never waits
/// for the consumer. The durable writer must receive its own independent copy.
struct AudioConsumerHandoff: Sendable {
    enum Offer: Equatable { case accepted, dropped(AudioHandoffGap), closed, invalid }
    let stream: AsyncStream<RecordingAudioBlock>
    private let continuation: AsyncStream<RecordingAudioBlock>.Continuation
    private let telemetry = AudioConsumerTelemetry()

    nonisolated init(capacity: Int, keepNewest: Bool = false) {
        precondition(capacity > 0)
        let pair = AsyncStream.makeStream(of: RecordingAudioBlock.self,
            bufferingPolicy: keepNewest ? .bufferingNewest(capacity) : .bufferingOldest(capacity))
        stream = pair.stream
        continuation = pair.continuation
    }

    nonisolated func offer(_ block: RecordingAudioBlock) -> Offer {
        guard block.isValid else { return .invalid }
        telemetry.observe(end: block.end)
        switch continuation.yield(block) {
        case .enqueued: return .accepted
        case .dropped(let dropped):
            _ = telemetry.dropped.wrappingAdd(1, ordering: .relaxed)
            return .dropped(AudioHandoffGap(sourceID: dropped.sourceID, range: AudioRange(start: dropped.start, end: dropped.end)))
        case .terminated: return .closed
        @unknown default: return .closed
        }
    }

    nonisolated var latestOfferedEnd: Double { Double(bitPattern: telemetry.latestEnd.load(ordering: .relaxed)) }
    nonisolated var droppedCount: UInt64 { telemetry.dropped.load(ordering: .relaxed) }
    nonisolated func finish() { continuation.finish() }
}

/// Used by one processing consumer after it dequeues each block. Missing ranges
/// cover both capture/writer loss and this consumer's own discarded work; they
/// do not infer the cause. Call finish only after the stream has drained.
struct AudioConsumerGapTracker: Sendable {
    enum TrackingError: Error { case invalidBlock, wrongSource, outOfOrder, invalidEnd }
    let sourceID: UUID
    private var lastEnd: Double = 0

    nonisolated init(sourceID: UUID) { self.sourceID = sourceID }

    nonisolated mutating func observe(_ block: RecordingAudioBlock) throws -> AudioHandoffGap? {
        guard block.isValid else { throw TrackingError.invalidBlock }
        guard block.sourceID == sourceID else { throw TrackingError.wrongSource }
        let tolerance = 2.0 / block.sampleRate
        guard block.start >= lastEnd - tolerance else { throw TrackingError.outOfOrder }
        let gap = block.start > lastEnd + tolerance
            ? AudioHandoffGap(sourceID: sourceID, range: AudioRange(start: lastEnd, end: block.start)) : nil
        lastEnd = block.end
        return gap
    }

    nonisolated func finish(at end: Double) throws -> AudioHandoffGap? {
        guard end.isFinite, end >= lastEnd - 0.000001 else { throw TrackingError.invalidEnd }
        guard end > lastEnd + 0.000001 else { return nil }
        return AudioHandoffGap(sourceID: sourceID, range: AudioRange(start: lastEnd, end: end))
    }
}

protocol RecordingChunkCommitting: Sendable {
    func prepareRecordingChunk(meetingID: UUID, revisionID: UUID, pending: PendingRecordingChunk) async throws
    func appendRecordingChunk(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                              sourceKind: String, chunk: AudioChunk, gaps: [AudioGap]) async throws
    func appendRecordingGaps(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                             sourceKind: String, gaps: [AudioGap]) async throws
}

/// The earliest detected source loss is shared with the writer without waiting
/// for its queue. Nonnegative finite Double bit patterns preserve numeric order.
final class RecordingSourceFailureMarker: Sendable {
    private let value = Atomic<UInt64>(UInt64.max)
    nonisolated init() {}
    nonisolated func mark(at seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        let desired = (seconds == 0 ? 0.0 : seconds).bitPattern
        var current = value.load(ordering: .acquiring)
        while desired < current {
            let result = value.compareExchange(expected: current, desired: desired, ordering: .acquiringAndReleasing)
            if result.exchanged { return }
            current = result.original
        }
    }
    nonisolated func firstFailure() -> Double? {
        let bits = value.load(ordering: .acquiring)
        return bits == UInt64.max ? nil : Double(bitPattern: bits)
    }
}

/// A shared monotonic host-time origin. A deferred origin is armed exactly
/// once at pipeline start, before either source can emit a block.
private final class DeferredRecordingOrigin: Sendable {
    let value = Atomic<UInt64>(UInt64.max)
    nonisolated init() {}
}

struct RecordingHostTimeline: Sendable {
    private enum Origin: Sendable { case fixed(UInt64), deferred(DeferredRecordingOrigin) }
    private let origin: Origin
    private let activeOffset: Double

    nonisolated init(originNanoseconds: UInt64, activeOffset: Double = 0) {
        precondition(originNanoseconds != UInt64.max && activeOffset.isFinite && activeOffset >= 0)
        origin = .fixed(originNanoseconds)
        self.activeOffset = activeOffset
    }
    nonisolated init(activeOffset: Double = 0) {
        precondition(activeOffset.isFinite && activeOffset >= 0)
        origin = .deferred(DeferredRecordingOrigin())
        self.activeOffset = activeOffset
    }

    nonisolated var activeStart: Double { activeOffset }

    /// Fixed origins support deterministic tests; a deferred timeline belongs
    /// to one pipeline and rejects a second attempt to arm it.
    nonisolated func arm(at timestamp: UInt64) -> Bool {
        guard timestamp != UInt64.max else { return false }
        switch origin {
        case .fixed: return true
        case .deferred(let shared):
            return shared.value.compareExchange(expected: UInt64.max, desired: timestamp,
                                                ordering: .acquiringAndReleasing).exchanged
        }
    }

    nonisolated func seconds(atHostNanoseconds timestamp: UInt64) -> Double? {
        let start: UInt64
        switch origin {
        case .fixed(let value): start = value
        case .deferred(let shared): start = shared.value.load(ordering: .acquiring)
        }
        guard start != UInt64.max, timestamp >= start else { return nil }
        let result = activeOffset + Double(timestamp - start) / 1_000_000_000
        return result.isFinite ? result : nil
    }
}

/// Small, platform-neutral boundaries used by a two-source recording pipeline.
/// Content-free counters scoped to one capture source. A nonzero count is a
/// warning even when the source could otherwise stop and finalize successfully.
struct RecordingCaptureDiagnostics: Equatable, Sendable {
    var writerDroppedBlocks = 0
    var invalidTimestampBlocks = 0
    var invalidFormatBlocks = 0
    var writerClosedBlocks = 0
    var consumerDroppedBlocks = 0
    var consumerClosedBlocks = 0
    var consumerInvalidBlocks = 0
    var sourceInterruptions = 0
    var sourceRuntimeErrors = 0
    var sourceSelectionChanged = false
    var sourceMonitoringUnavailable = false
    var sourceSuppressedBlocks = 0
    /// From this session-relative time, some selected application audio may be missing.
    var sourceFailureStart: Double? = nil
    var callbackCount = 0
    var maxCallbackNanoseconds: UInt64 = 0
    var callbackDeadlineOverruns = 0
    var level: Float = 0
    var receivedAudio = false
}

protocol RecordingCaptureSource: Sendable {
    func start() async throws
    /// Returns only after callbacks from this source have drained.
    func stop() async throws
    func diagnostics() async -> RecordingCaptureDiagnostics
}

extension RecordingCaptureSource {
    func diagnostics() async -> RecordingCaptureDiagnostics { RecordingCaptureDiagnostics() }
}

protocol RecordingIngressFinishing: Sendable {
    func finish(at end: Double) async throws
    func finish(at end: Double, sourceFailureFrom start: Double?) async throws
    func writerHasFailed() async -> Bool
}

extension RecordingIngressFinishing {
    func writerHasFailed() async -> Bool { false }
}

protocol RecordingMonotonicClock: Sendable {
    nonisolated func nowNanoseconds() -> UInt64
}
