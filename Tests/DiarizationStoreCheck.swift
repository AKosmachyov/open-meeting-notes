import Foundation
@main struct DiarizationStoreCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-diarization-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), id = UUID(), audio = UUID(), first = UUID(), second = UUID()
        let range = AudioRange(start: 0, end: 10)
        func chunk(_ path: String, _ start: Double, _ end: Double) -> AudioChunk { .init(id: UUID(), relativePath: path, originalRange: .init(start: start, end: end)) }
        let sources = [AudioSource(id: first, kind: "microphone", chunks: [chunk("one.caf", 0, 5), chunk("two.caf", 6, 10)]), AudioSource(id: second, kind: "application", chunks: [chunk("three.caf", 0, 10)])]
        let provenance = DiarizationProvenance(modelID: "model", modelVersion: "1", runtimeVersion: "runtime")
        let prior = DiarizationRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: range, provenance: provenance, turns: [])
        let note = GeneratedNotes(id: UUID(), transcriptRevisionID: UUID(), text: "retain")
        try await store.save(Meeting(id: id, title: "fixture", createdAt: .now, audio: sources, audioRevisionID: audio, activeRange: range, diarizationRevisions: [prior], notes: [note]))
        func job(_ id: UUID) -> DiarizationJob { .init(id: id, inputRevisionID: audio, originalRange: range, provenance: provenance, state: .queued) }
        let speaker = UUID(), other = UUID(), foreign = UUID()
        func turn(_ source: UUID, _ speaker: UUID?, _ a: Double, _ b: Double) -> SpeakerTurn { .init(id: UUID(), sourceID: source, speakerID: speaker, originalRange: .init(start: a, end: b)) }
        let turns = [turn(first, speaker, 0, 2), turn(first, other, 1, 3), turn(first, nil, 3, 4), turn(second, foreign, 0, 2)]
        func result(_ turns: [SpeakerTurn]) -> DiarizationRevision { .init(id: UUID(), sourceAudioRevisionID: audio, originalRange: range, provenance: provenance, turns: turns) }
        let firstJob = UUID(); try await store.enqueueDiarization(meetingID: id, job: job(firstJob)); try await store.startDiarization(meetingID: id, jobID: firstJob)
        do { try await store.completeDiarization(meetingID: id, jobID: firstJob, revision: result([turn(first, speaker, 4, 7)])); fatalError("turn crossing missing audio accepted") } catch DiarizationError.invalidOutput {}
        do { try await store.completeDiarization(meetingID: id, jobID: firstJob, revision: result([turn(first, speaker, 0, 2), turn(second, speaker, 0, 2)])); fatalError("cross-source identity implied") } catch DiarizationError.invalidOutput {}
        let accepted = result(turns); try await store.completeDiarization(meetingID: id, jobID: firstJob, revision: accepted)
        let reopened = LocalMeetingRepository(root: root); var state = try await reopened.list()[0]
        precondition(state.diarizationRevisions == [prior, accepted] && state.diarizationJobs?.last?.state == .completed && state.notes[0].isStale == true)
        let cancelled = UUID(); try await reopened.enqueueDiarization(meetingID: id, job: job(cancelled)); try await reopened.startDiarization(meetingID: id, jobID: cancelled)
        try await reopened.cancelDiarization(meetingID: id, jobID: cancelled)
        do { try await reopened.completeDiarization(meetingID: id, jobID: cancelled, revision: result(turns)); fatalError("cancelled output published") } catch ProcessingError.invalidTransition {}
        let older = UUID(), newer = UUID()
        for value in [older, newer] { try await reopened.enqueueDiarization(meetingID: id, job: job(value)); try await reopened.startDiarization(meetingID: id, jobID: value) }
        do { try await reopened.completeDiarization(meetingID: id, jobID: older, revision: result(turns)); fatalError("superseded output published") } catch ProcessingError.invalidTransition {}
        let replacement = result(turns); try await reopened.completeDiarization(meetingID: id, jobID: newer, revision: replacement)
        try await reopened.recoverInterruptedProcessing()
        state = try await reopened.list()[0]
        precondition(state.diarizationJobs?.first(where: { $0.id == older })?.failure == .interrupted && state.diarizationRevisions?.last == replacement)
        let stale = UUID(); try await reopened.enqueueDiarization(meetingID: id, job: job(stale)); try await reopened.startDiarization(meetingID: id, jobID: stale)
        try await reopened.replaceAudio(meetingID: id, expectedRevisionID: audio, newRevisionID: UUID(), sources: sources, activeRange: range)
        do { try await reopened.completeDiarization(meetingID: id, jobID: stale, revision: result(turns)); fatalError("stale audio output published") } catch ProcessingError.staleInput {}
        state = try await reopened.list()[0]
        precondition(state.diarizationRevisions?.last == replacement)

        // Short capture gaps may be padded for inference, but the resulting
        // turn must be split before publication, retaining its speaker ID.
        let gapID = UUID(), gapAudio = UUID(), gapSource = UUID(), gapJob = UUID()
        let coverage = [AudioRange(start: 0, end: 5), AudioRange(start: 5.01, end: 10)]
        try await store.save(Meeting(id: gapID, title: "Short gap", createdAt: .now,
            audio: [.init(id: gapSource, kind: "application", chunks: [chunk("gap-one.caf", 0, 5), chunk("gap-two.caf", 5.01, 10)])],
            audioRevisionID: gapAudio))
        try await store.enqueueDiarization(meetingID: gapID, job: .init(id: gapJob, inputRevisionID: gapAudio,
            originalRange: nil, provenance: provenance, state: .queued))
        try await store.startDiarization(meetingID: gapID, jobID: gapJob)
        func gapResult(_ ranges: [AudioRange]) -> DiarizationRevision {
            .init(id: UUID(), sourceAudioRevisionID: gapAudio, originalRange: nil, provenance: provenance,
                  turns: ranges.map { turn(gapSource, speaker, $0.start, $0.end) })
        }
        let spanning = AudioRange(start: 4, end: 7)
        do {
            try await store.completeDiarization(meetingID: gapID, jobID: gapJob, revision: gapResult([spanning]))
            fatalError("turn crossing short capture gap accepted")
        } catch DiarizationError.invalidOutput {}
        let clipped = DiarizationTurnCoverage.intersections(spanning, coverage: coverage)
        precondition(clipped == [.init(start: 4, end: 5), .init(start: 5.01, end: 7)])
        precondition(DiarizationTurnCoverage.intersections(.init(start: 5, end: 5.01), coverage: coverage).isEmpty)
        precondition(DiarizationTurnCoverage.intersections(.init(start: 1, end: 2), coverage: coverage) == [.init(start: 1, end: 2)])
        let gapRevision = gapResult(clipped)
        try await store.completeDiarization(meetingID: gapID, jobID: gapJob, revision: gapRevision)
        let savedGap = try await store.list().first { $0.id == gapID }
        precondition(savedGap?.diarizationRevisions?.last == gapRevision && savedGap?.diarizationJobs?.last?.state == .completed)
        print("Diarization store checks passed")
    }
}
