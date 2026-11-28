import Foundation

@MainActor struct ImportTranscript {
    let repository: any TranscriptImportStore
    let runner: TranscriptJobRunner
    let noteRunner: NoteGenerationRunner
    let files: any TranscriptFileReading
    func callAsFunction(meetingID: UUID, url: URL) async throws {
        guard let meeting = try await repository.list().first(where: { $0.id == meetingID }),
              let audioID = meeting.audioRevisionID else { throw AudioSelectionError.unavailable }
        let originalDuration = max(meeting.recordingSession?.activeDuration ?? 0, meeting.audio.flatMap(\.chunks).map(\.originalRange.end).max() ?? 0)
        let timeline = try ActiveAudioTimeline(originalDuration: originalDuration, activeRange: meeting.activeRange)
        let data = try await files.read(url)
        let imported: ImportedTranscript
        switch url.pathExtension.lowercased() {
        case "txt": imported = try TranscriptImport.plain(data)
        case "vtt": imported = try TranscriptImport.webVTT(data, timeline: timeline)
        default: throw TranscriptImportError.unsupportedFeature
        }
        let jobs = meeting.jobs.filter { $0.state == .running || $0.state == .queued }.map(\.id)
        let notes = meeting.noteGenerationJobs?.filter { $0.state == .running || $0.state == .queued }.map(\.id) ?? []
        _ = try await repository.importTranscript(meetingID: meetingID, expectedAudioID: audioID,
            expectedSelectionID: meeting.audioSelection?.id, expectedTranscriptID: meeting.transcriptRevisions.last?.id, imported: imported)
        await runner.cancelAfterDeletion(jobs)
        await noteRunner.cancelAfterDeletion(notes)
    }
}
