import Foundation

actor CapturingDiagnostics: ProcessingDiagnostics {
    var events: [ProcessingDiagnosticEvent] = []
    func record(_ event: ProcessingDiagnosticEvent) { events.append(event) }
    func values() -> [ProcessingDiagnosticEvent] { events }
}

actor Signal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func fire() { fired = true; let pending = waiters; waiters.removeAll(); pending.forEach { $0.resume() } }
    func wait() async { if fired { return }; await withCheckedContinuation { waiters.append($0) } }
}

@main struct ProcessingCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("processing-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root)
        let audioID = UUID()
        var meeting = Meeting(id: UUID(), title: "secret meeting title", createdAt: .now)
        meeting.audioRevisionID = audioID
        let old = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "private transcript")
        meeting.transcriptRevisions = [old]
        try await store.save(meeting)
        let jobID = UUID()
        try await store.enqueue(meetingID: meeting.id, job: ProcessingJob(id: jobID, state: .queued, inputRevisionID: audioID, checkpoint: nil))
        try await store.start(meetingID: meeting.id, jobID: jobID)
        try await store.checkpoint(meetingID: meeting.id, jobID: jobID, progress: 0.5, checkpoint: 12)
        try await store.fail(meetingID: meeting.id, jobID: jobID, failure: .interrupted)
        let retryID = UUID()
        try await store.retry(meetingID: meeting.id, jobID: jobID, newJobID: retryID)
        let afterRetry = try await store.list()[0]
        precondition(afterRetry.transcriptRevisions == [old] && afterRetry.jobs.last?.checkpoint == 12)
        try await store.start(meetingID: meeting.id, jobID: retryID)
        let log = CapturingDiagnostics()
        let coordinator = ProcessingCoordinator(store: store, diagnostics: log)
        try await coordinator.cancel(meetingID: meeting.id, jobID: retryID)
        let result = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "new private transcript")
        do { try await coordinator.completeTranscript(meetingID: meeting.id, jobID: retryID, revision: result); fatalError("Cancelled job committed") } catch ProcessingError.invalidTransition {}
        let cancelled = try await store.list()[0]
        precondition(cancelled.transcriptRevisions == [old])
        let nextID = UUID()
        try await store.retry(meetingID: meeting.id, jobID: retryID, newJobID: nextID)
        try await store.start(meetingID: meeting.id, jobID: nextID)
        try await store.replaceAudio(meetingID: meeting.id, expectedRevisionID: audioID, newRevisionID: UUID(), sources: [], activeRange: nil)
        do { try await coordinator.completeTranscript(meetingID: meeting.id, jobID: nextID, revision: result); fatalError("Stale job committed") } catch ProcessingError.staleInput {}
        let final = try await LocalMeetingRepository(root: root).list()[0]
        precondition(final.transcriptRevisions == [old])
        let events = await log.values().map(\.rawValue).joined(separator: ",")
        precondition(events == "cancelled,rejected,rejected")
        precondition(!events.contains("private") && !events.contains("secret"))
        // A retry creates one new attempt on the saved audio and invokes the supplied engine.
        let retryMeetingID = UUID(), retryAudioID = UUID(), failedID = UUID()
        try await store.save(Meeting(id: retryMeetingID, title: "Retry", createdAt: .now, audioRevisionID: retryAudioID))
        try await store.enqueue(meetingID: retryMeetingID, job: ProcessingJob(id: failedID, state: .queued, inputRevisionID: retryAudioID))
        try await store.start(meetingID: retryMeetingID, jobID: failedID)
        try await store.fail(meetingID: retryMeetingID, jobID: failedID, failure: .interrupted)
        let retryRunner = TranscriptJobRunner(store: store, diagnostics: log)
        let retryUseCase = RetryTranscriptProcessing(store: store, runner: retryRunner, diagnostics: log)
        let newAttempt = try await retryUseCase(meetingID: retryMeetingID, failedJobID: failedID) {
            TranscriptRevision(id: UUID(), sourceAudioRevisionID: retryAudioID, originalRange: nil, text: "retried")
        }
        let retryStopped = await retryRunner.waitUntilStopped([newAttempt], timeout: .seconds(2))
        precondition(retryStopped)
        let retried = try await store.list().first { $0.id == retryMeetingID }!
        precondition(retried.audioRevisionID == retryAudioID && retried.jobs.last?.state == .completed && retried.transcriptRevisions.last?.text == "retried")
        do { _ = try await retryUseCase(meetingID: retryMeetingID, failedJobID: failedID) { fatalError("duplicate retry ran") }; fatalError("duplicate retry accepted") } catch ProcessingError.invalidTransition {}
        // Simultaneous retry clicks for one failed attempt create at most one job.
        let raceRetryMeeting = UUID(), raceRetryAudio = UUID(), raceFailedID = UUID()
        try await store.save(Meeting(id: raceRetryMeeting, title: "Retry race", createdAt: .now, audioRevisionID: raceRetryAudio))
        try await store.enqueue(meetingID: raceRetryMeeting, job: ProcessingJob(id: raceFailedID, state: .queued, inputRevisionID: raceRetryAudio))
        try await store.start(meetingID: raceRetryMeeting, jobID: raceFailedID)
        try await store.fail(meetingID: raceRetryMeeting, jobID: raceFailedID, failure: .interrupted)
        let accepted = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    do {
                        _ = try await retryUseCase(meetingID: raceRetryMeeting, failedJobID: raceFailedID) {
                            TranscriptRevision(id: UUID(), sourceAudioRevisionID: raceRetryAudio, originalRange: nil, text: "retry")
                        }
                        return true
                    } catch { return false }
                }
            }
            var count = 0
            for await success in group { if success { count += 1 } }
            return count
        }
        let retryRace = try await store.list().first { $0.id == raceRetryMeeting }!
        precondition(accepted == 1 && retryRace.jobs.count == 2)
        // A later attempt wins even when an older running attempt finishes afterward.
        let supersedeMeetingID = UUID(), supersedeAudioID = UUID(), firstID = UUID(), secondID = UUID()
        var supersedeMeeting = Meeting(id: supersedeMeetingID, title: "Supersede", createdAt: .now)
        supersedeMeeting.audioRevisionID = supersedeAudioID
        try await store.save(supersedeMeeting)
        for id in [firstID, secondID] {
            try await store.enqueue(meetingID: supersedeMeetingID, job: ProcessingJob(id: id, state: .queued, inputRevisionID: supersedeAudioID, checkpoint: nil))
            try await store.start(meetingID: supersedeMeetingID, jobID: id)
        }
        let newer = TranscriptRevision(id: UUID(), sourceAudioRevisionID: supersedeAudioID, originalRange: nil, text: "newer")
        try await store.completeTranscript(meetingID: supersedeMeetingID, jobID: secondID, revision: newer)
        do { try await store.completeTranscript(meetingID: supersedeMeetingID, jobID: firstID, revision: newer); fatalError("Older attempt committed") } catch ProcessingError.staleInput {}
        let superseded = try await store.list().first { $0.id == supersedeMeetingID }!
        precondition(superseded.transcriptRevisions == [newer])
        // A stale metadata edit cannot restore old job state or delete a successful result.
        supersedeMeeting.title = "Renamed"
        try await store.save(supersedeMeeting)
        let afterStaleSave = try await store.list().first { $0.id == supersedeMeetingID }!
        precondition(afterStaleSave.title == "Renamed" && afterStaleSave.transcriptRevisions == [newer] && afterStaleSave.jobs.count == 2)
        // Race cancellation and completion against the same serialized store transaction.
        for _ in 0..<30 {
            let raceMeetingID = UUID(), raceAudioID = UUID(), raceJobID = UUID()
            var raceMeeting = Meeting(id: raceMeetingID, title: "Race", createdAt: .now)
            raceMeeting.audioRevisionID = raceAudioID
            try await store.save(raceMeeting)
            try await store.enqueue(meetingID: raceMeetingID, job: ProcessingJob(id: raceJobID, state: .queued, inputRevisionID: raceAudioID, checkpoint: nil))
            try await store.start(meetingID: raceMeetingID, jobID: raceJobID)
            let raceResult = TranscriptRevision(id: UUID(), sourceAudioRevisionID: raceAudioID, originalRange: nil, text: "result")
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await store.cancel(meetingID: raceMeetingID, jobID: raceJobID) }
                group.addTask { try? await store.completeTranscript(meetingID: raceMeetingID, jobID: raceJobID, revision: raceResult) }
            }
            let race = try await store.list().first { $0.id == raceMeetingID }!
            precondition((race.jobs[0].state == .cancelled && race.transcriptRevisions.isEmpty) || (race.jobs[0].state == .completed && race.transcriptRevisions == [raceResult]))
        }
        // Cancellation also signals a running operation, not just its durable job state.
        let runMeetingID = UUID(), runAudioID = UUID(), runJobID = UUID()
        var runMeeting = Meeting(id: runMeetingID, title: "Running", createdAt: .now)
        runMeeting.audioRevisionID = runAudioID
        try await store.save(runMeeting)
        try await store.enqueue(meetingID: runMeetingID, job: ProcessingJob(id: runJobID, state: .queued, inputRevisionID: runAudioID, checkpoint: nil))
        let started = Signal(), stopped = Signal()
        let runner = TranscriptJobRunner(store: store, diagnostics: log)
        try await runner.start(meetingID: runMeetingID, jobID: runJobID) {
            await started.fire()
            do { try await Task.sleep(for: .seconds(60)) } catch { await stopped.fire(); throw error }
            return TranscriptRevision(id: UUID(), sourceAudioRevisionID: runAudioID, originalRange: nil, text: "late")
        }
        await started.wait()
        try await runner.cancel(meetingID: runMeetingID, jobID: runJobID)
        await stopped.wait()
        let runRecord = try await store.list().first { $0.id == runMeetingID }!
        precondition(runRecord.jobs[0].state == .cancelled && runRecord.transcriptRevisions.isEmpty)
        // Deletion persists cancellation before signalling the in-flight task.
        let deleteMeetingID = UUID(), deleteAudioID = UUID(), deleteJobID = UUID()
        try await store.save(Meeting(id: deleteMeetingID, title: "Delete", createdAt: .now, audioRevisionID: deleteAudioID))
        try await store.enqueue(meetingID: deleteMeetingID, job: ProcessingJob(id: deleteJobID, state: .queued, inputRevisionID: deleteAudioID))
        let deletionStarted = Signal(), deletionStopped = Signal()
        try await runner.start(meetingID: deleteMeetingID, jobID: deleteJobID) {
            await deletionStarted.fire()
            do { try await Task.sleep(for: .seconds(60)) } catch { await deletionStopped.fire(); throw error }
            return TranscriptRevision(id: UUID(), sourceAudioRevisionID: deleteAudioID, originalRange: nil, text: "late")
        }
        await deletionStarted.wait()
        let deletionJobs = try await store.beginDeletion(meetingID: deleteMeetingID)
        await runner.cancelAfterDeletion(deletionJobs)
        await deletionStopped.wait()
        let pending = try await store.pendingDeletions().first { $0.id == deleteMeetingID }!
        precondition(pending.jobs.first?.state == .cancelled && pending.transcriptRevisions.isEmpty)
        // A non-cooperative worker must stop before its files are removed.
        let slowMeetingID = UUID(), slowAudioID = UUID(), slowJobID = UUID()
        try await store.save(Meeting(id: slowMeetingID, title: "Slow", createdAt: .now, audioRevisionID: slowAudioID))
        try await store.enqueue(meetingID: slowMeetingID, job: ProcessingJob(id: slowJobID, state: .queued, inputRevisionID: slowAudioID))
        let slowStarted = Signal(), releaseSlow = Signal()
        try await runner.start(meetingID: slowMeetingID, jobID: slowJobID) {
            await slowStarted.fire()
            await releaseSlow.wait()
            return TranscriptRevision(id: UUID(), sourceAudioRevisionID: slowAudioID, originalRange: nil, text: "late")
        }
        await slowStarted.wait()
        let slowJobs = try await store.beginDeletion(meetingID: slowMeetingID)
        await runner.cancelAfterDeletion(slowJobs)
        let stoppedTooEarly = await runner.waitUntilStopped(slowJobs, timeout: .milliseconds(100))
        precondition(!stoppedTooEarly)
        await releaseSlow.fire()
        let eventuallyStopped = await runner.waitUntilStopped(slowJobs, timeout: .seconds(2))
        precondition(eventuallyStopped)
        let slowPending = try await store.pendingDeletions().first { $0.id == slowMeetingID }!
        precondition(slowPending.transcriptRevisions.isEmpty)
        print("Processing checks passed")
    }
}
