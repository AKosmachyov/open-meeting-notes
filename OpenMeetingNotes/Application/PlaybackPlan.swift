import Foundation

/// A source remains on the original recording timeline; missing intervals are
/// silence and must not shift later chunks earlier.
nonisolated struct PlaybackPlan: Sendable {
    struct Segment: Sendable, Equatable {
        let chunkID: UUID
        let sourceID: UUID
        let relativePath: String
        let sourceOffset: Double
        let start: Double
        let duration: Double
    }
    enum PlanError: Error { case invalidChunks }
    let timeline: ActiveAudioTimeline
    let segments: [Segment]

    init(meeting: Meeting, sourceID: UUID?) throws {
        let duration = max(meeting.recordingSession?.activeDuration ?? 0,
                           meeting.audio.flatMap(\.chunks).map(\.originalRange.end).max() ?? 0)
        timeline = try ActiveAudioTimeline(originalDuration: duration, activeRange: meeting.activeRange)
        let sources = sourceID.map { id in meeting.audio.filter { $0.id == id } } ?? meeting.audio
        guard !sources.isEmpty else { throw PlanError.invalidChunks }
        var result: [Segment] = []
        for source in sources {
          var lastEnd = 0.0
          for chunk in source.chunks.sorted(by: { $0.originalRange.start < $1.originalRange.start }) {
            let range = chunk.originalRange
            guard range.start.isFinite, range.end.isFinite, range.start >= lastEnd - 0.000001,
                  range.end > range.start else { throw PlanError.invalidChunks }
            lastEnd = range.end
            guard let clipped = timeline.intersection(range),
                  let start = timeline.activeTime(forOriginal: clipped.start) else { continue }
            result.append(Segment(chunkID: chunk.id, sourceID: source.id, relativePath: chunk.relativePath,
                                  sourceOffset: clipped.start - range.start,
                                  start: start, duration: clipped.end - clipped.start))
          }
        }
        segments = result.sorted { $0.start < $1.start }
    }
}
