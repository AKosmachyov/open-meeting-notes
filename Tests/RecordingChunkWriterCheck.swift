import AVFoundation
import Foundation

actor ChunkCommitter: RecordingChunkCommitting {
    func prepareRecordingChunk(meetingID: UUID, revisionID: UUID, pending: PendingRecordingChunk) async throws {}
    struct Entry { let chunk: AudioChunk; let gaps: [AudioGap] }
    private(set) var entries: [Entry] = []
    var fail = false
    func appendRecordingChunk(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                              sourceKind: String, chunk: AudioChunk, gaps: [AudioGap]) throws {
        if fail { throw TestError.commit }
        entries.append(Entry(chunk: chunk, gaps: gaps))
    }
    func appendRecordingGaps(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                             sourceKind: String, gaps: [AudioGap]) throws {
        if fail { throw TestError.commit }
    }
    func setFail() { fail = true }
    func values() -> [Entry] { entries }
}
actor GatedCommitter: RecordingChunkCommitting {
    func prepareRecordingChunk(meetingID: UUID, revisionID: UUID, pending: PendingRecordingChunk) async throws {}
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    func appendRecordingChunk(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                              sourceKind: String, chunk: AudioChunk, gaps: [AudioGap]) async throws {
        if !entered {
            entered = true
            waiter?.resume()
            waiter = nil
            await withCheckedContinuation { gate = $0 }
        }
    }
    func appendRecordingGaps(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                             sourceKind: String, gaps: [AudioGap]) async throws {}
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { gate?.resume(); gate = nil }
}
actor PausingRepositoryCommitter: RecordingChunkCommitting {
    let repository: LocalMeetingRepository
    private var first = true
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    init(repository: LocalMeetingRepository) { self.repository = repository }
    func prepareRecordingChunk(meetingID: UUID, revisionID: UUID, pending: PendingRecordingChunk) async throws {
        try await repository.prepareRecordingChunk(meetingID: meetingID, revisionID: revisionID, pending: pending)
    }
    func appendRecordingChunk(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                              sourceKind: String, chunk: AudioChunk, gaps: [AudioGap]) async throws {
        if first {
            first = false
            entered = true
            waiter?.resume(); waiter = nil
            await withCheckedContinuation { gate = $0 }
        }
        try await repository.appendRecordingChunk(meetingID: meetingID, revisionID: revisionID, sourceID: sourceID,
                                                    sourceKind: sourceKind, chunk: chunk, gaps: gaps)
    }
    func appendRecordingGaps(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                             sourceKind: String, gaps: [AudioGap]) async throws {
        try await repository.appendRecordingGaps(meetingID: meetingID, revisionID: revisionID, sourceID: sourceID,
                                                   sourceKind: sourceKind, gaps: gaps)
    }
    func waitUntilEntered() async { if entered { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { gate?.resume(); gate = nil }
}
actor PointGatedCommitter: RecordingChunkCommitting {
    let repository: LocalMeetingRepository
    let failPoint: Bool
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    init(repository: LocalMeetingRepository, failPoint: Bool) { self.repository = repository; self.failPoint = failPoint }
    func prepareRecordingChunk(meetingID: UUID, revisionID: UUID, pending: PendingRecordingChunk) async throws {
        try await repository.prepareRecordingChunk(meetingID: meetingID, revisionID: revisionID, pending: pending)
    }
    func appendRecordingChunk(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                              sourceKind: String, chunk: AudioChunk, gaps: [AudioGap]) async throws {
        try await repository.appendRecordingChunk(meetingID: meetingID, revisionID: revisionID, sourceID: sourceID,
                                                   sourceKind: sourceKind, chunk: chunk, gaps: gaps)
    }
    func appendRecordingGaps(meetingID: UUID, revisionID: UUID, sourceID: UUID,
                             sourceKind: String, gaps: [AudioGap]) async throws {
        if gaps.contains(where: { $0.reason == .sourceFailure && $0.range.start == $0.range.end }) {
            entered = true; waiter?.resume(); waiter = nil
            await withCheckedContinuation { gate = $0 }
            if failPoint { throw TestError.commit }
        }
        try await repository.appendRecordingGaps(meetingID: meetingID, revisionID: revisionID, sourceID: sourceID,
                                                  sourceKind: sourceKind, gaps: gaps)
    }
    func waitUntilEntered() async { if entered { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { gate?.resume(); gate = nil }
}
actor CompletionFlag {
    var done = false
    func mark() { done = true }
    func isDone() -> Bool { done }
}
private enum TestError: Error { case commit }

@main struct RecordingChunkWriterCheck {
    static func block(_ source: UUID, start: Double, frames: Int = 800) -> RecordingAudioBlock {
        let samples = (0..<frames).map { Float(sin(Double($0) * 2 * .pi * 440 / 8000) * 0.25) }
        let bytes = samples.withUnsafeBytes { Data($0) }
        return RecordingAudioBlock(sourceID: source, start: start, sampleRate: 8000, channels: 1, samples: bytes)
    }
    static func main() async throws {
        let timeline = RecordingHostTimeline(originNanoseconds: 10_000_000_000)
        precondition(timeline.seconds(atHostNanoseconds: 9_999_999_999) == nil)
        precondition(timeline.seconds(atHostNanoseconds: 11_500_000_000) == 1.5)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recording-writer-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = UUID(), meeting = UUID(), revision = UUID()
        let committer = ChunkCommitter()
        let writer = RecordingChunkWriter(root: root, meetingID: meeting, revisionID: revision, sourceID: source,
                                          sourceKind: "microphone", maxChunkSeconds: 0.2, committer: committer)
        try await writer.append(block(source, start: 0))
        try await writer.append(block(source, start: 0.1))
        try await writer.append(block(source, start: 0.5))
        try await writer.finish()
        let entries = await committer.values()
        precondition(entries.count == 2 && entries[0].chunk.originalRange == AudioRange(start: 0, end: 0.2))
        precondition(entries[1].gaps.count == 1 && abs(entries[1].gaps[0].range.start - 0.2) < 0.00001 && entries[1].gaps[0].range.end == 0.5)
        for entry in entries {
            let url = root.appendingPathComponent("audio").appendingPathComponent(entry.chunk.relativePath)
            let file = try AVAudioFile(forReading: url)
            precondition(file.length > 0 && file.processingFormat.sampleRate == 8000, "Committed CAF must be playable")
            guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 800) else { fatalError("Buffer allocation failed") }
            try file.read(into: pcm)
            guard let channel = pcm.floatChannelData?[0] else { fatalError("Expected float audio") }
            precondition((0..<Int(pcm.frameLength)).contains { abs(channel[$0]) > 0.1 }, "Committed audio must retain the tone")
        }
        // Tiny per-buffer clock drift must not accumulate into a false overlap.
        let driftSource = UUID(), driftCommitter = ChunkCommitter()
        let driftWriter = RecordingChunkWriter(root: root, meetingID: UUID(), revisionID: UUID(), sourceID: driftSource,
                                               sourceKind: "microphone", maxChunkSeconds: 20, committer: driftCommitter)
        for index in 0..<100 {
            try await driftWriter.append(block(driftSource, start: Double(index) * (0.1 - 0.00001)))
        }
        try await driftWriter.finish()
        let driftEntries = await driftCommitter.values()
        precondition(driftEntries.count == 1 && driftEntries[0].gaps.isEmpty)
        precondition(abs(driftEntries[0].chunk.originalRange.end - 10) < 0.00001)
        let overlapWriter = RecordingChunkWriter(root: root, meetingID: UUID(), revisionID: UUID(), sourceID: source,
                                                 sourceKind: "microphone", committer: ChunkCommitter())
        try await overlapWriter.append(block(source, start: 0))
        do { try await overlapWriter.append(block(source, start: 0.09)); fatalError("Significant overlap was accepted") }
        catch RecordingChunkWriter.WriterError.overlappingAudio {}
        // Exercise the actual atomic metadata repository, including re-opening it.
        let storageRoot = root.appendingPathComponent("repository")
        let repository = LocalMeetingRepository(root: storageRoot)
        let persistedMeetingID = UUID(), persistedRevisionID = UUID(), persistedSourceID = UUID()
        var persisted = Meeting(id: persistedMeetingID, title: "Recording", createdAt: .now)
        persisted.audioRevisionID = persistedRevisionID
        try await repository.save(persisted)
        let repositoryWriter = RecordingChunkWriter(root: storageRoot, meetingID: persistedMeetingID,
                                                     revisionID: persistedRevisionID, sourceID: persistedSourceID,
                                                     sourceKind: "microphone", maxChunkSeconds: 0.1, committer: repository)
        try await repositoryWriter.append(block(persistedSourceID, start: 0))
        try await repositoryWriter.append(block(persistedSourceID, start: 0.3))
        try await repositoryWriter.finish()
        let reopened = try await LocalMeetingRepository(root: storageRoot).list()
        precondition(reopened[0].audio.first?.chunks.count == 2 && reopened[0].audioGaps?.count == 1)
        precondition(reopened[0].audioRevisionID == persistedRevisionID)
        let oldChunks = reopened[0].audio[0].chunks
        let failingRepository = LocalMeetingRepository(root: storageRoot, writeData: { _, _ in throw TestError.commit })
        let uncommittedWriter = RecordingChunkWriter(root: storageRoot, meetingID: persistedMeetingID,
                                                      revisionID: persistedRevisionID, sourceID: UUID(),
                                                      sourceKind: "system", maxChunkSeconds: 0.1, committer: failingRepository)
        let orphanSource = UUID()
        // The source identity mismatch is rejected before writing anything.
        do { try await uncommittedWriter.append(block(orphanSource, start: 0)); fatalError("Wrong source accepted") }
        catch RecordingChunkWriter.WriterError.wrongSource {}
        let failedSource = UUID()
        let failedCommitWriter = RecordingChunkWriter(root: storageRoot, meetingID: persistedMeetingID,
                                                       revisionID: persistedRevisionID, sourceID: failedSource,
                                                       sourceKind: "system", maxChunkSeconds: 0.1, committer: failingRepository)
        try await failedCommitWriter.append(block(failedSource, start: 0))
        do { try await failedCommitWriter.finish(); fatalError("Expected metadata failure") }
        catch TestError.commit {}
        let afterFailedCommit = try await LocalMeetingRepository(root: storageRoot).list()
        precondition(afterFailedCommit[0].audio[0].chunks == oldChunks, "Previous metadata must survive failure")
        let orphanDirectory = storageRoot.appendingPathComponent("audio/\(persistedMeetingID.uuidString)/\(failedSource.uuidString)")
        let orphans = try FileManager.default.contentsOfDirectory(atPath: orphanDirectory.path)
        precondition(orphans.allSatisfy { $0.hasSuffix(".staging.caf") }, "Failed preparation must not promote audio before its coordinates are durable")
        // A source that begins after session origin has an explicit leading gap.
        let delayedSource = UUID(), delayedCommitter = ChunkCommitter()
        let delayedWriter = RecordingChunkWriter(root: root, meetingID: UUID(), revisionID: UUID(), sourceID: delayedSource,
                                                  sourceKind: "system", maxChunkSeconds: 0.1, committer: delayedCommitter)
        try await delayedWriter.append(block(delayedSource, start: 0.2))
        try await delayedWriter.finish()
        let delayedEntries = await delayedCommitter.values()
        precondition(delayedEntries[0].gaps[0].range == AudioRange(start: 0, end: 0.2))
        precondition(delayedEntries[0].chunk.originalRange.start == 0.2)
        let handoff = AudioConsumerHandoff(capacity: 1)
        let invalid = RecordingAudioBlock(sourceID: source, start: 0, sampleRate: 0, channels: 1, samples: Data([0, 0, 0, 0]))
        precondition(handoff.offer(invalid) == .invalid)
        precondition(handoff.offer(block(source, start: 0)) == .accepted)
        precondition(handoff.offer(block(source, start: 0.1)) == .dropped(AudioHandoffGap(sourceID: source, range: AudioRange(start: 0.1, end: 0.2))))
        handoff.finish()
        precondition(handoff.offer(block(source, start: 0.2)) == .closed)
        // A stalled metadata commit must not block writing the next chunk.
        let gated = GatedCommitter()
        let gatedWriter = RecordingChunkWriter(root: root, meetingID: UUID(), revisionID: UUID(), sourceID: source,
                                                sourceKind: "microphone", maxChunkSeconds: 0.1, committer: gated)
        try await gatedWriter.append(block(source, start: 0))
        await gated.waitUntilEntered()
        try await gatedWriter.append(block(source, start: 0.1))
        precondition(gatedWriter.diagnostics().pendingChunks == 2)
        let stopCompleted = CompletionFlag()
        let pendingStop = Task { try await gatedWriter.finish(); await stopCompleted.mark() }
        try await Task.sleep(for: .milliseconds(30))
        let stoppedEarly = await stopCompleted.isDone()
        precondition(!stoppedEarly, "Stop must wait for durable finalization")
        await gated.release()
        try await pendingStop.value
        precondition(gatedWriter.diagnostics().pendingChunks == 0)
        // A permanently slow disk cannot create an unbounded descriptor backlog.
        let backlogGate = GatedCommitter()
        let backlogWriter = RecordingChunkWriter(root: root, meetingID: UUID(), revisionID: UUID(), sourceID: source,
            sourceKind: "microphone", maxChunkSeconds: 0.09, committer: backlogGate)
        try await backlogWriter.append(block(source, start: 0))
        await backlogGate.waitUntilEntered()
        for index in 1..<4 { try await backlogWriter.append(block(source, start: Double(index) / 10)) }
        do { try await backlogWriter.append(block(source, start: 0.4)); fatalError("Unbounded finalization backlog") }
        catch RecordingChunkWriter.WriterError.finalizationOverload {}
        precondition(backlogWriter.diagnostics().peakPendingChunks == 4)
        await backlogGate.release()
        do { try await backlogWriter.finish(); fatalError("Backlog failure was swallowed") }
        catch RecordingChunkWriter.WriterError.failed {}
        precondition(backlogWriter.diagnostics().pendingChunks == 0)
        // An unread consumer may fill up, but writing still completes independently.
        let slowConsumer = AudioConsumerHandoff(capacity: 1)
        let independentCommitter = ChunkCommitter()
        let independentWriter = RecordingChunkWriter(root: root, meetingID: UUID(), revisionID: UUID(), sourceID: source,
                                                       sourceKind: "system", maxChunkSeconds: 0.2, maxPendingChunks: 8, committer: independentCommitter)
        var dropped = 0
        for index in 0..<10 {
            let item = block(source, start: Double(index) / 10)
            if case .dropped = slowConsumer.offer(item) { dropped += 1 }
            try await independentWriter.append(item)
        }
        try await independentWriter.finish()
        let independentEntries = await independentCommitter.values()
        precondition(dropped == 9 && !independentEntries.isEmpty && abs(independentEntries.last!.chunk.originalRange.end - 1) < 0.00001)
        // A pre-existing meeting-directory symlink must not create source files outside storage.
        let escapeRoot = root.appendingPathComponent("escape-root")
        let external = root.appendingPathComponent("outside")
        let escapedMeeting = UUID()
        try FileManager.default.createDirectory(at: escapeRoot.appendingPathComponent("audio"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: escapeRoot.appendingPathComponent("audio/\(escapedMeeting.uuidString)"), withDestinationURL: external)
        let escapedWriter = RecordingChunkWriter(root: escapeRoot, meetingID: escapedMeeting, revisionID: UUID(), sourceID: source,
                                                 sourceKind: "microphone", committer: ChunkCommitter())
        do { try await escapedWriter.append(block(source, start: 0)); fatalError("Symlink directory was accepted") }
        catch RecordingChunkWriter.WriterError.unsafeDirectory {}
        let externalItems = try FileManager.default.contentsOfDirectory(atPath: external.path)
        precondition(externalItems.isEmpty)
        // Capture and processing remain independent while finalization stalls.
        let pumpRoot = root.appendingPathComponent("pump")
        let pumpRepository = LocalMeetingRepository(root: pumpRoot)
        let pumpMeetingID = UUID(), pumpRevisionID = UUID(), pumpSourceID = UUID()
        try await pumpRepository.save(Meeting(id: pumpMeetingID, title: "Pump", createdAt: .now,
                                             audioRevisionID: pumpRevisionID))
        let pausedCommitter = PausingRepositoryCommitter(repository: pumpRepository)
        let pumpWriter = RecordingChunkWriter(root: pumpRoot, meetingID: pumpMeetingID, revisionID: pumpRevisionID,
            sourceID: pumpSourceID, sourceKind: "system", maxChunkSeconds: 0.09, committer: pausedCommitter)
        let ingress = RecordingWriterIngress(writer: pumpWriter, sourceID: pumpSourceID)
        precondition(ingress.offer(block(UUID(), start: 0)) == .wrongSource)
        precondition(ingress.offer(block(pumpSourceID, start: 0)) == .accepted)
        await pausedCommitter.waitUntilEntered()
        let consumer = AudioConsumerHandoff(capacity: 1)
        let router = RecordingAudioRouter(writer: ingress, consumer: consumer)
        let firstRouted = router.offer(block(pumpSourceID, start: 0.1))
        precondition(firstRouted.writer == .accepted && firstRouted.consumer == .accepted)
        let secondRouted = router.offer(block(pumpSourceID, start: 0.2))
        precondition(secondRouted.writer == .accepted)
        if case .dropped = secondRouted.consumer {} else { fatalError("Expected consumer overload") }
        consumer.finish()
        for _ in 0..<200 {
            if pumpWriter.diagnostics().pendingChunks == 3 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(pumpWriter.diagnostics().pendingChunks == 3, "Audio drain must continue during commit")
        await pausedCommitter.release()
        try await pumpWriter.waitForFinalization()
        let afterConsumerEnd = router.offer(block(pumpSourceID, start: 0.3))
        precondition(afterConsumerEnd.writer == .accepted && afterConsumerEnd.consumer == .closed)
        try await ingress.finish(at: 0.5)
        let pumpResult = try await LocalMeetingRepository(root: pumpRoot).list()[0]
        precondition(pumpResult.audio[0].chunks.count == 4)
        let gaps = pumpResult.audioGaps!
        precondition(gaps.count == 1 && gaps[0].sourceID == pumpSourceID)
        precondition(abs(gaps[0].range.start - 0.4) < 0.00001 && gaps[0].range.end == 0.5)
        precondition(ingress.offer(block(pumpSourceID, start: 0.5)) == .closed)
        // Source selection changes can make a continuous tap partially silent;
        // preserve that uncertainty even when chunks contain timestamps and audio.
        let sourceFailureID = UUID(), sourceFailureMeeting = UUID(), sourceFailureRevision = UUID()
        let failureRepository = LocalMeetingRepository(root: root.appendingPathComponent("source-failure"))
        try await failureRepository.save(Meeting(id: sourceFailureMeeting, title: "Failure", createdAt: .now,
                                                  audioRevisionID: sourceFailureRevision))
        let sourceFailureWriter = RecordingChunkWriter(root: root.appendingPathComponent("source-failure"), meetingID: sourceFailureMeeting,
            revisionID: sourceFailureRevision, sourceID: sourceFailureID, sourceKind: "application", maxChunkSeconds: 0.1, committer: failureRepository)
        let sourceFailureIngress = RecordingWriterIngress(writer: sourceFailureWriter, sourceID: sourceFailureID, capacity: 4)
        sourceFailureIngress.markSourceFailure(at: .nan)
        sourceFailureIngress.markSourceFailure(at: -1)
        sourceFailureIngress.markSourceFailure(at: 0.05)
        sourceFailureIngress.markSourceFailure(at: 0.08)
        precondition(sourceFailureIngress.offer(block(sourceFailureID, start: 0)) == .accepted)
        var persistedBeforeStop = false
        for _ in 0..<200 {
            let live = try await failureRepository.list()[0]
            if live.audioGaps?.contains(where: { $0.reason == .sourceFailure }) == true { persistedBeforeStop = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(persistedBeforeStop, "Source failure must be committed with the chunk before stop")
        try await sourceFailureIngress.finish(at: 0.2, sourceFailureFrom: 0.05)
        let savedFailure = try await failureRepository.list()[0]
        precondition(savedFailure.audio[0].chunks.count == 1)
        let failureGaps = savedFailure.audioGaps!.filter { $0.sourceID == sourceFailureID && $0.reason == .sourceFailure && $0.range.end > $0.range.start }.sorted { $0.range.start < $1.range.start }
        precondition(failureGaps.count == 2 && failureGaps[0].range.start == 0.05 && failureGaps[0].range.end == 0.1)
        precondition(failureGaps[1].range.start == 0.1 && failureGaps[1].range.end == 0.2)
        // Hold the writer while later blocks are queued. Once a process scope
        // change is observed, retain only samples before its cutoff.
        let cutoffRoot = root.appendingPathComponent("cutoff")
        let cutoffRepository = LocalMeetingRepository(root: cutoffRoot)
        let cutoffMeeting = UUID(), cutoffRevision = UUID(), cutoffSource = UUID()
        try await cutoffRepository.save(Meeting(id: cutoffMeeting, title: "Cutoff", createdAt: .now,
                                                 audioRevisionID: cutoffRevision))
        let cutoffCommitter = PausingRepositoryCommitter(repository: cutoffRepository)
        let cutoffWriter = RecordingChunkWriter(root: cutoffRoot, meetingID: cutoffMeeting, revisionID: cutoffRevision,
                                                sourceID: cutoffSource, sourceKind: "application", maxChunkSeconds: 0.1,
                                                committer: cutoffCommitter)
        let cutoffIngress = RecordingWriterIngress(writer: cutoffWriter, sourceID: cutoffSource, capacity: 4,
                                                    cutoffOnSourceFailure: true)
        precondition(cutoffIngress.offer(block(cutoffSource, start: 0)) == .accepted)
        await cutoffCommitter.waitUntilEntered()
        cutoffIngress.markSourceFailure(at: 0.15)
        precondition(cutoffIngress.offer(block(cutoffSource, start: 0.1)) == .accepted)
        precondition(cutoffIngress.offer(block(cutoffSource, start: 0.2)) == .accepted)
        await cutoffCommitter.release()
        try await cutoffIngress.finish(at: 0.3, sourceFailureFrom: 0.15)
        let cutoffResult = try await cutoffRepository.list()[0]
        let chunks = cutoffResult.audio.first { $0.id == cutoffSource }!.chunks
        precondition(chunks.count == 2 && abs(chunks[1].originalRange.end - 0.15) <= 1.0 / 8000)
        let lastFile = try AVAudioFile(forReading: cutoffRoot.appendingPathComponent("audio").appendingPathComponent(chunks[1].relativePath))
        precondition(lastFile.length <= 400 && lastFile.length >= 399, "Partial block must stop at the cutoff")
        precondition(cutoffResult.audioGaps!.contains { $0.reason == .missingInput && $0.range.end == 0.3 })
        // Stop must wait for the independent failure-point write. Even if it
        // fails, accepted audio and the final interval still get finalized.
        let pointRoot = root.appendingPathComponent("point-failure")
        let pointRepository = LocalMeetingRepository(root: pointRoot)
        let pointMeeting = UUID(), pointRevision = UUID(), pointSource = UUID()
        try await pointRepository.save(Meeting(id: pointMeeting, title: "Point failure", createdAt: .now,
                                                audioRevisionID: pointRevision))
        let pointCommitter = PointGatedCommitter(repository: pointRepository, failPoint: true)
        let pointWriter = RecordingChunkWriter(root: pointRoot, meetingID: pointMeeting, revisionID: pointRevision,
                                               sourceID: pointSource, sourceKind: "microphone", committer: pointCommitter)
        let pointIngress = RecordingWriterIngress(writer: pointWriter, sourceID: pointSource, capacity: 2)
        precondition(pointIngress.offer(block(pointSource, start: 0)) == .accepted)
        pointIngress.markSourceFailure(at: 0.05)
        await pointCommitter.waitUntilEntered()
        let completed = CompletionFlag()
        let pointFinish = Task {
            do { try await pointIngress.finish(at: 0.2, sourceFailureFrom: 0.05); await completed.mark(); return false }
            catch { await completed.mark(); return true }
        }
        for _ in 0..<100 { await Task.yield() }
        let completedEarly = await completed.isDone()
        precondition(!completedEarly, "Stop returned before loss-point persistence finished")
        await pointCommitter.release()
        let pointFailed = await pointFinish.value
        precondition(pointFailed, "Loss-point storage failure must be surfaced")
        let pointSaved = try await pointRepository.list()[0]
        precondition(pointSaved.audio[0].chunks.count == 1, "Accepted audio must still be finalized")
        precondition(pointSaved.audioGaps!.contains { $0.reason == .sourceFailure && $0.range.end > $0.range.start })
        let ingressFailureCommitter = ChunkCommitter()
        await ingressFailureCommitter.setFail()
        let ingressFailureWriter = RecordingChunkWriter(root: root, meetingID: UUID(), revisionID: UUID(), sourceID: source,
                                                        sourceKind: "system", maxChunkSeconds: 0.1, committer: ingressFailureCommitter)
        let failingIngress = RecordingWriterIngress(writer: ingressFailureWriter, sourceID: source, capacity: 1)
        precondition(failingIngress.offer(block(source, start: 0)) == .accepted)
        var observedFailure = false
        for _ in 0..<200 {
            if await failingIngress.writerHasFailed() { observedFailure = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(observedFailure, "A drain failure must be visible before stop")
        do { try await failingIngress.finish(at: 0.1); fatalError("Writer failure was swallowed") }
        catch TestError.commit {}
        precondition(failingIngress.offer(block(source, start: 0.1)) == .closed)
        let failingCommitter = ChunkCommitter()
        await failingCommitter.setFail()
        let failedWriter = RecordingChunkWriter(root: root, meetingID: UUID(), revisionID: UUID(), sourceID: source,
                                                sourceKind: "system", maxChunkSeconds: 0.1, committer: failingCommitter)
        try await failedWriter.append(block(source, start: 0))
        do { try await failedWriter.finish(); fatalError("Expected commit failure") } catch TestError.commit {}
        do { try await failedWriter.append(block(source, start: 0.1)); fatalError("Failed writer accepted audio") } catch RecordingChunkWriter.WriterError.failed {}
        print("Recording chunk writer checks passed")
    }
}
