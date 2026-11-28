import Foundation
import AppKit

@MainActor private final class FakeDiscovery: CaptureSourceDiscovery {
    func microphoneAuthorization() -> CaptureAuthorization { .authorized }
    func requestMicrophoneAuthorization() async -> CaptureAuthorization { .authorized }
    func microphones() throws -> [MicrophoneSource] { [MicrophoneSource(id: "mic", name: "Mic")] }
    func applications() throws -> [ApplicationAudioSource] {
        [ApplicationAudioSource(id: "app", processObjectIDs: [1], processIDs: [2], isOutputActive: true)]
    }
}
@MainActor private final class FakeMicMonitor: MicrophoneActivityMonitoring {
    func start(deviceID: String, onLevel: @escaping @Sendable (Float) -> Void) async throws {}
    func stop() async throws {}
}
@MainActor private final class FakeAppMonitor: ProcessAudioActivityMonitoring {
    func start(processObjectIDs: [UInt32], onLevel: @escaping @Sendable (Float) -> Void) async throws {}
    func stop() async throws {}
}
private actor FakeJournal: RecordingSessionJournal {
    func persist(state: PersistedRecordingState, activeDuration: Double) async throws {}
}
private actor RepositoryJournal: RecordingSessionJournal {
    let repository: LocalMeetingRepository
    let meetingID: UUID
    let revisionID: UUID
    init(repository: LocalMeetingRepository, meetingID: UUID, revisionID: UUID) {
        self.repository = repository; self.meetingID = meetingID; self.revisionID = revisionID
    }
    func persist(state: PersistedRecordingState, activeDuration: Double) async throws {
        try await repository.updateRecordingSession(meetingID: meetingID, revisionID: revisionID, state: state, activeDuration: activeDuration)
    }
}
private actor FakeSegment: RecordingSessionSegment {
    let mic: UUID, app: UUID, end: Double
    private var waiter: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    private var entered = false
    private let hold: Bool
    private let finishGate: CreationGate?
    init(mic: UUID, app: UUID, end: Double, hold: Bool, finishGate: CreationGate? = nil) {
        self.mic = mic; self.app = app; self.end = end; self.hold = hold; self.finishGate = finishGate
    }
    func begin() async throws -> [UUID: RecordingTrackOutcome] {
        if hold { entered = true; waiter?.resume(); waiter = nil; await withCheckedContinuation { gate = $0 } }
        return [mic: .running, app: .running]
    }
    func finish() async throws -> [UUID: RecordingTrackStatus] {
        if let finishGate { await finishGate.hold() }
        let status = RecordingTrackStatus(outcome: .finished, diagnostics: RecordingCaptureDiagnostics(), writerFailed: false, end: end)
        return [mic: status, app: status]
    }
    func currentActiveTime() async -> Double? { end }
    func currentStatus() async -> [UUID: RecordingTrackStatus] {
        var microphone = RecordingCaptureDiagnostics()
        microphone.level = 0.25
        microphone.receivedAudio = true
        let micStatus = RecordingTrackStatus(outcome: .running, diagnostics: microphone, writerFailed: false, end: nil)
        let appStatus = RecordingTrackStatus(outcome: .running, diagnostics: RecordingCaptureDiagnostics(), writerFailed: true, end: nil)
        return [mic: micStatus, app: appStatus]
    }
    func waitUntilEntered() async { if entered { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { gate?.resume(); gate = nil }
}
private actor RetrySegment: RecordingSessionSegment {
    let mic: UUID, app: UUID
    private(set) var finishes = 0
    init(mic: UUID, app: UUID) { self.mic = mic; self.app = app }
    func begin() async throws -> [UUID: RecordingTrackOutcome] { [mic: .running, app: .running] }
    func finish() async throws -> [UUID: RecordingTrackStatus] {
        finishes += 1
        let done = RecordingTrackStatus(outcome: .finished, diagnostics: RecordingCaptureDiagnostics(), writerFailed: false, end: 1)
        let pending = RecordingTrackStatus(outcome: .stopFailed, diagnostics: RecordingCaptureDiagnostics(), writerFailed: false, end: nil)
        return [mic: done, app: finishes == 1 ? pending : done]
    }
    func currentActiveTime() async -> Double? { 1 }
}
private struct RetryFactory: RecordingSessionSegmentFactory {
    let segment: RetrySegment
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment { segment }
}
private actor CreationGate {
    private var entered = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    func hold() async {
        entered = true; waiting?.resume(); waiting = nil
        await withCheckedContinuation { gate = $0 }
    }
    func waitUntilEntered() async { if entered { return }; await withCheckedContinuation { waiting = $0 } }
    func release() { gate?.resume(); gate = nil }
}
private actor FakeFactory: RecordingSessionSegmentFactory {
    var segments: [FakeSegment]
    init(_ segments: [FakeSegment]) { self.segments = segments }
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment { segments.removeFirst() }
}

private actor FailedSourceSegment: RecordingSessionSegment {
    let mic: UUID, app: UUID
    let bothFailed: Bool
    init(mic: UUID, app: UUID, bothFailed: Bool = false) { self.mic = mic; self.app = app; self.bothFailed = bothFailed }
    func begin() -> [UUID: RecordingTrackOutcome] { [mic: .startFailed, app: bothFailed ? .startFailed : .running] }
    func finish() -> [UUID: RecordingTrackStatus] {
        [mic: .init(outcome: .finishedAfterStartFailure, diagnostics: .init(), writerFailed: false, end: 2),
         app: .init(outcome: bothFailed ? .finishedAfterStartFailure : .finished, diagnostics: .init(), writerFailed: false, end: 2)]
    }
    func currentActiveTime() -> Double? { 2 }
}
private struct StartupFailureFactory: RecordingSessionSegmentFactory {
    let mic: UUID, app: UUID
    let bothFailed: Bool
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment {
        FailedSourceSegment(mic: mic, app: app, bothFailed: bothFailed)
    }
}
private actor FailedSourceFactory: RecordingSessionSegmentFactory {
    let mic: UUID, app: UUID
    private var count = 0
    init(mic: UUID, app: UUID) { self.mic = mic; self.app = app }
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment {
        count += 1
        return count == 1 ? FakeSegment(mic: mic, app: app, end: 1, hold: false) : FailedSourceSegment(mic: mic, app: app)
    }
}

private actor SelectionFactory: RecordingSessionSegmentFactory {
    let selection: RecordingSourceSelection
    let mic: UUID, app: UUID
    private(set) var observed: [String] = []
    init(selection: RecordingSourceSelection, mic: UUID, app: UUID) { self.selection = selection; self.mic = mic; self.app = app }
    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment {
        let current = await selection.get()
        observed.append("\(current.microphone)|\(current.application)|\(activeOffset)")
        return FakeSegment(mic: mic, app: app, end: activeOffset + 1, hold: false)
    }
}

private actor FakeSpeakerAnalyzer: LiveSpeakerAnalyzing {
    let enabled: Bool
    private(set) var closeCount = 0
    func close() async { closeCount += 1 }
    init(enabled: Bool = true) { self.enabled = enabled }
    func available() async -> Bool { enabled }
    func analyze(_ blocks: [RecordingAudioBlock]) async throws -> [SpeakerTurn] {
        guard let first = blocks.first, let last = blocks.last else { return [] }
        return [SpeakerTurn(id: UUID(), sourceID: first.sourceID, speakerID: UUID(), originalRange: .init(start: first.start, end: last.end))]
    }
}

private actor SlowSpeakerAnalyzer: LiveSpeakerAnalyzing {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    private(set) var closeCount = 0
    func available() async -> Bool { true }
    func analyze(_ blocks: [RecordingAudioBlock]) async throws -> [SpeakerTurn] {
        entered = true
        await withCheckedContinuation { waiter = $0 }
        return []
    }
    func close() async { closeCount += 1 }
    func release() { waiter?.resume(); waiter = nil }
}

@main struct RecordingSessionModelCheck {
    @MainActor static func main() async throws {
        var selectedModelID: String?
        var speakerStarts = 0
        let automatic = await startAutomaticRecordingProcessing(models: {
            [LiveModelOption(modelID: "local", name: "Local", detail: ""), LiveModelOption(modelID: nil, name: "Apple", detail: "")]
        }, transcribe: { selectedModelID = $0; return true }, speakers: { speakerStarts += 1; return true })
        precondition(automatic.transcriptionStarted && automatic.speakersStarted && selectedModelID == "local" && speakerStarts == 1, "Automatic processing must use the preferred file model")
        let noSpeakers = await startAutomaticRecordingProcessing(models: { [LiveModelOption(modelID: nil, name: "Apple", detail: "")] }, transcribe: { _ in true }, speakers: { false })
        precondition(noSpeakers.transcriptionStarted && !noSpeakers.speakersStarted && noSpeakers.failureMessage?.contains("Transcription started") == true)
        let unavailable = await startAutomaticRecordingProcessing(models: { throw CocoaError(.fileReadUnknown) },
            transcribe: { _ in fatalError("No model should be selected") }, speakers: { speakerStarts += 1; return true })
        precondition(!unavailable.transcriptionStarted && unavailable.speakersStarted && speakerStarts == 2, "Speaker processing must start even if model loading fails")
        let modelGate = CreationGate()
        let waiting = Task { @MainActor in
            await startAutomaticRecordingProcessing(models: {
                await modelGate.hold()
                return [LiveModelOption(modelID: nil, name: "Apple", detail: "")]
            }, transcribe: { _ in true }, speakers: { speakerStarts += 1; return true })
        }
        await modelGate.waitUntilEntered()
        for _ in 0..<100 where speakerStarts < 3 { try await Task.sleep(for: .milliseconds(5)) }
        precondition(speakerStarts == 3, "Slow model preparation must not delay speaker processing")
        await modelGate.release()
        let waitingResult = await waiting.value
        precondition(waitingResult.transcriptionStarted && waitingResult.speakersStarted)
        let speakerSource = UUID()
        let speaker = LiveSpeakerCoordinator(sourceID: speakerSource, analyzer: FakeSpeakerAnalyzer(), windowDuration: 1)
        await speaker.start()
        let pcm = [Float](repeating: 0.25, count: 8_000).withUnsafeBufferPointer { Data(buffer: $0) }
        let block = RecordingAudioBlock(sourceID: speakerSource, start: 2, sampleRate: 8_000, channels: 1, samples: pcm)
        precondition(speaker.input.offer(block) == .accepted)
        for _ in 0..<100 {
            if !(await speaker.snapshot()).windows.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let detected = await speaker.snapshot()
        precondition(detected.windows.count == 1 && detected.windows[0].range == .init(start: 2, end: 3))
        precondition(detected.windows[0].turns.count == 1 && detected.windows[0].turns[0].sourceID == speakerSource)
        await speaker.end()
        let gapped = LiveSpeakerCoordinator(sourceID: speakerSource, analyzer: FakeSpeakerAnalyzer(), windowDuration: 1)
        await gapped.start()
        let halfPCM = [Float](repeating: 0.25, count: 4_000).withUnsafeBufferPointer { Data(buffer: $0) }
        precondition(gapped.input.offer(RecordingAudioBlock(sourceID: speakerSource, start: 0, sampleRate: 8_000, channels: 1, samples: halfPCM)) == .accepted)
        precondition(gapped.input.offer(block) == .accepted)
        for _ in 0..<100 {
            if !(await gapped.snapshot()).windows.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let gapSnapshot = await gapped.snapshot()
        precondition(gapSnapshot.droppedWindows == 1 && gapSnapshot.windows.first?.range == .init(start: 2, end: 3), "A capture gap must not be treated as continuous audio")
        await gapped.end()
        let formatChange = LiveSpeakerCoordinator(sourceID: speakerSource, analyzer: FakeSpeakerAnalyzer(), windowDuration: 1)
        await formatChange.start()
        precondition(formatChange.input.offer(RecordingAudioBlock(sourceID: speakerSource, start: 0, sampleRate: 8_000, channels: 1, samples: halfPCM)) == .accepted)
        let stereoPCM = [Float](repeating: 0.25, count: 16_000).withUnsafeBufferPointer { Data(buffer: $0) }
        precondition(formatChange.input.offer(RecordingAudioBlock(sourceID: speakerSource, start: 0.5, sampleRate: 8_000, channels: 2, samples: stereoPCM)) == .accepted)
        for _ in 0..<100 {
            if !(await formatChange.snapshot()).windows.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let changedFormat = await formatChange.snapshot()
        precondition(changedFormat.windows.first?.range == .init(start: 0.5, end: 1.5) && changedFormat.droppedWindows == 1, "A source format change must start a fresh analysis window")
        await formatChange.end()
        let unavailableSpeaker = LiveSpeakerCoordinator(sourceID: speakerSource, analyzer: FakeSpeakerAnalyzer(enabled: false))
        await unavailableSpeaker.start()
        for _ in 0..<100 {
            if (await unavailableSpeaker.snapshot()).state == .unavailable { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let unavailableSnapshot = await unavailableSpeaker.snapshot()
        precondition(unavailableSnapshot.state == .unavailable)
        let missingCatalog = LiveSpeakerCoordinator(sourceID: speakerSource, analyzer: UnavailableLiveSpeakerAnalyzer())
        await missingCatalog.start()
        for _ in 0..<100 {
            if (await missingCatalog.snapshot()).state == .unavailable { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let missingCatalogStatus = await missingCatalog.snapshot()
        precondition(missingCatalogStatus.state == .unavailable, "Missing speaker models must be visible")
        await missingCatalog.end()
        let closeAnalyzer = FakeSpeakerAnalyzer()
        let closeOther = UUID()
        let firstSpeaker = LiveSpeakerCoordinator(sourceID: speakerSource, analyzer: closeAnalyzer, windowDuration: 1)
        let secondSpeaker = LiveSpeakerCoordinator(sourceID: closeOther, analyzer: closeAnalyzer, windowDuration: 1)
        let wrapped = SpeakerRecordingSessionSegment(recording: FakeSegment(mic: speakerSource, app: closeOther, end: 3, hold: false), speakers: [speakerSource: firstSpeaker, closeOther: secondSpeaker], analyzer: closeAnalyzer)
        _ = try await wrapped.begin()
        precondition(firstSpeaker.input.offer(block) == .accepted)
        let otherBlock = RecordingAudioBlock(sourceID: closeOther, start: 2, sampleRate: 8_000, channels: 1, samples: pcm)
        precondition(secondSpeaker.input.offer(otherBlock) == .accepted)
        _ = try await wrapped.finish()
        for _ in 0..<100 {
            if await closeAnalyzer.closeCount == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let firstWindow = await firstSpeaker.snapshot()
        let secondWindow = await secondSpeaker.snapshot()
        let closeCount = await closeAnalyzer.closeCount
        precondition(firstWindow.windows.count == 1 && secondWindow.windows.count == 1 && closeCount == 1, "Both sources drain before their shared model is released")
        let slowAnalyzer = SlowSpeakerAnalyzer()
        let slowSpeaker = LiveSpeakerCoordinator(sourceID: speakerSource, analyzer: slowAnalyzer, windowDuration: 1)
        let slowOther = LiveSpeakerCoordinator(sourceID: closeOther, analyzer: slowAnalyzer, windowDuration: 1)
        let slowWrapped = SpeakerRecordingSessionSegment(recording: FakeSegment(mic: speakerSource, app: closeOther, end: 3, hold: false), speakers: [speakerSource: slowSpeaker, closeOther: slowOther], analyzer: slowAnalyzer)
        _ = try await slowWrapped.begin()
        precondition(slowSpeaker.input.offer(block) == .accepted)
        for _ in 0..<100 {
            if await slowAnalyzer.entered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let enteredSlowInference = await slowAnalyzer.entered
        precondition(enteredSlowInference)
        let beforeFinish = ContinuousClock.now
        _ = try await slowWrapped.finish()
        precondition(beforeFinish.duration(to: .now) < .seconds(1), "Slow speaker inference must not delay recording stop")
        let prematureClose = await slowAnalyzer.closeCount
        precondition(prematureClose == 0, "The model must remain available until inference finishes")
        await slowAnalyzer.release()
        for _ in 0..<100 {
            if await slowAnalyzer.closeCount == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let eventualClose = await slowAnalyzer.closeCount
        precondition(eventualClose == 1, "The model must be released after inference drains")
        let sources = CaptureSourcesModel(discovery: FakeDiscovery(), monitor: FakeMicMonitor(), processMonitor: FakeAppMonitor())
        sources.refresh(); sources.selectedMicrophoneID = "mic"; sources.selectedApplicationID = "app"
        let mic = UUID(), app = UUID(), first = FakeSegment(mic: mic, app: app, end: 1, hold: true)
        let stopGate = CreationGate()
        var consecutiveSessions = 0
        let consecutiveModel = RecordingSessionModel { _, _, _ in
            consecutiveSessions += 1
            let segment = FakeSegment(mic: mic, app: app, end: consecutiveSessions == 1 ? 7_200 : 1,
                hold: false, finishGate: consecutiveSessions == 1 ? stopGate : nil)
            return RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: FakeFactory([segment]), journal: FakeJournal()))
        }
        await consecutiveModel.start(sources: sources)
        let slowStop = Task { await consecutiveModel.stop() }
        await stopGate.waitUntilEntered()
        precondition(consecutiveModel.busy && consecutiveModel.menuStatus == "Saving recording",
                     "The saving status must appear immediately while the old call drains")
        await consecutiveModel.start(sources: sources)
        precondition(consecutiveSessions == 1, "Capture must not overlap the previous call's finalization")
        await stopGate.release()
        await slowStop.value
        precondition(!consecutiveModel.busy && consecutiveModel.state == .finished)
        await consecutiveModel.start(sources: sources)
        precondition(consecutiveSessions == 2 && consecutiveModel.state == .recording && consecutiveModel.elapsed == 1,
                     "A fresh call must start at its own timeline after a long call finishes saving")
        await consecutiveModel.stop()
        for bothFailed in [false, true] {
            var sessionCount = 0
            let restartModel = RecordingSessionModel { _, _, _ in
                sessionCount += 1
                let factory: any RecordingSessionSegmentFactory = sessionCount == 1
                    ? FakeFactory([FakeSegment(mic: mic, app: app, end: 7_200, hold: false)])
                    : StartupFailureFactory(mic: mic, app: app, bothFailed: bothFailed)
                return RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                    coordinator: RecordingSessionCoordinator(factory: factory, journal: FakeJournal()))
            }
            await restartModel.start(sources: sources)
            await restartModel.stop()
            let oldID = restartModel.meetingID
            precondition(restartModel.state == .finished && restartModel.elapsed == 7_200)
            await restartModel.start(sources: sources)
            precondition(restartModel.meetingID != oldID && sessionCount == 2)
            precondition(restartModel.state == .paused && restartModel.errorMessage?.contains("could not start") == true,
                         "A failed input on the next call must pause and report the failure instead of pretending to record")
            await restartModel.resume()
            precondition(restartModel.state == .paused && restartModel.errorMessage != nil,
                         "A failed retry must remain paused and release capture resources")
            await restartModel.stop()
            precondition(restartModel.state == .finished)
        }
        let selection = RecordingSourceSelection(microphone: "mic", application: "app")
        let selectionFactory = SelectionFactory(selection: selection, mic: mic, app: app)
        let switchModel = RecordingSessionModel { _, _, _ in
            RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: selectionFactory, journal: FakeJournal()), sources: selection)
        }
        await switchModel.start(sources: sources)
        precondition(switchModel.state == .recording && switchModel.canChangeCaptureSources)
        let changed = await switchModel.changeCaptureSources(microphone: "other mic", application: "other app")
        let observed = await selectionFactory.observed
        precondition(changed && switchModel.state == .recording && observed == ["mic|app|0.0", "other mic|other app|1.0"],
                     "Changing sources must finish the old segment before resuming with the new selection")
        await switchModel.stop()
        let failedSelection = RecordingSourceSelection(microphone: "mic", application: "app")
        let failedSwitchModel = RecordingSessionModel { _, _, _ in
            RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: FailedSourceFactory(mic: mic, app: app), journal: FakeJournal()), sources: failedSelection)
        }
        await failedSwitchModel.start(sources: sources)
        let attempted = await failedSwitchModel.changeCaptureSources(microphone: "unavailable")
        precondition(attempted && failedSwitchModel.state == .paused && failedSwitchModel.errorMessage != nil,
                     "A partially failed source switch must pause capture and tell the user")
        await failedSwitchModel.stop()
        let processingGate = CreationGate()
        let pendingSegment = FakeSegment(mic: mic, app: app, end: 1, hold: false)
        let pendingModel = RecordingSessionModel(loadInitialLiveModels: { .init(options: [], defaultModelID: nil) },
            makeSession: { _, _, _, _, _, _, _ in
                RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                    coordinator: RecordingSessionCoordinator(factory: FakeFactory([pendingSegment]), journal: FakeJournal()))
            }, onFinished: { _ in
                await processingGate.hold()
                return .init(transcriptionStarted: true, speakersStarted: true)
            })
        await pendingModel.start(sources: sources)
        let pendingID = pendingModel.meetingID!
        await pendingModel.stop()
        await processingGate.waitUntilEntered()
        precondition(pendingModel.startingProcessingIDs.contains(pendingID), "Starting background work must be visible before a job is queued")
        await processingGate.release()
        for _ in 0..<100 where pendingModel.startingProcessingIDs.contains(pendingID) { await Task.yield() }
        precondition(!pendingModel.startingProcessingIDs.contains(pendingID), "Starting state must clear after job preparation")
        let historyRoot = FileManager.default.temporaryDirectory.appendingPathComponent("omn-start-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: historyRoot) }
        let historyRepository = LocalMeetingRepository(root: historyRoot)
        let startedID = UUID(), startedRevision = UUID()
        let historySegment = FakeSegment(mic: mic, app: app, end: 1, hold: false)
        let historyModel = RecordingSessionModel { title, _, _ in
            try await historyRepository.save(Meeting(id: startedID, title: title, createdAt: .now,
                audio: [.init(id: mic, kind: "microphone", chunks: []), .init(id: app, kind: "application", chunks: [])], audioRevisionID: startedRevision))
            return RecordingSessionHandle(meetingID: startedID, microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: FakeFactory([historySegment]),
                    journal: RepositoryJournal(repository: historyRepository, meetingID: startedID, revisionID: startedRevision)))
        }
        await historyModel.start(sources: sources)
        let startedHistory = try await LoadMeetingHistory(repository: historyRepository)()
        precondition(historyModel.state == .recording && startedHistory.first?.id == startedID && startedHistory.first?.recordingSession?.state == .recording,
                     "A started meeting must appear in history before pause or stop")
        await historyModel.stop()
        var terminationJobs = 0
        let terminationSegment = FakeSegment(mic: mic, app: app, end: 1, hold: false)
        let terminationModel = RecordingSessionModel(loadInitialLiveModels: { .init(options: [], defaultModelID: nil) },
            makeSession: { _, _, _, _, _, _, _ in
                RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                    coordinator: RecordingSessionCoordinator(factory: FakeFactory([terminationSegment]), journal: FakeJournal()))
            }, onFinished: { _ in terminationJobs += 1; return .init(transcriptionStarted: true, speakersStarted: true) })
        await terminationModel.start(sources: sources)
        await terminationModel.prepareForTermination()
        await Task.yield()
        precondition(terminationModel.state == .finished && terminationJobs == 0, "Quitting must not launch new processing jobs")
        let systemSegment = FakeSegment(mic: mic, app: app, end: 1, hold: false)
        var selectedScope: String?
        let systemModel = RecordingSessionModel { _, _, scope in
            selectedScope = scope
            return RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: FakeFactory([systemSegment]), journal: FakeJournal()))
        }
        sources.selectedApplicationID = nil
        await systemModel.start(sources: sources)
        precondition(selectedScope == nil, "Specific-app capture requires an app")
        await systemModel.start(sources: sources, allSystemAudio: true)
        precondition(selectedScope == RecordingSessionModel.allSystemAudio && systemModel.state == .recording,
                     "System audio can start without a selected app")
        await systemModel.stop()
        sources.selectedApplicationID = "app"
        var receivedSelection: InitialLiveModelSelection?
        var processedMeetings: [UUID] = []
        let choiceSegment = FakeSegment(mic: mic, app: app, end: 1, hold: false)
        let choiceModel = RecordingSessionModel(loadInitialLiveModels: {
            InitialLiveModelChoices(options: [LiveModelOption(modelID: nil, name: "Apple", detail: ""),
                                              LiveModelOption(modelID: "local", name: "Local", detail: "")], defaultModelID: "local")
        }, makeSession: { _, _, _, _, _, selection, languages in
            receivedSelection = selection
            precondition(languages == ["ru-RU"])
            return RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: FakeFactory([choiceSegment]), journal: FakeJournal()))
        }, onFinished: { id in processedMeetings.append(id); return .init(transcriptionStarted: false, speakersStarted: true) })
        let languageModel = RecordingSessionModel(loadInitialLiveModels: { .init(options: [], defaultModelID: nil) },
            loadLanguageDefaults: { ["ru-RU", "en-US"] }, makeSession: { _, _, _, _, _, _, _ in fatalError("Not recording") })
        precondition(languageModel.languageOverride == nil && languageModel.inheritedLanguages == ["ru-RU", "en-US"])
        languageModel.useInheritedLanguages(false)
        precondition(languageModel.languageOverride == ["ru-RU", "en-US"])
        languageModel.selectSeries(MeetingSeries(id: UUID(), title: "Series", participants: [], preferredLanguages: ["fr-FR"]))
        precondition(languageModel.inheritedLanguages == ["fr-FR"] && languageModel.languageOverride == nil)
        languageModel.useInheritedLanguages(false)
        precondition(languageModel.languageOverride == ["fr-FR"])
        languageModel.selectSeries(nil)
        precondition(languageModel.inheritedLanguages == ["ru-RU", "en-US"])
        let mutedSeries = MeetingSeries(id: UUID(), title: "Muted series", participants: [], liveTranscriptionEnabled: false)
        choiceModel.selectSeries(mutedSeries)
        precondition(!choiceModel.liveTranscriptionEnabled, "An explicit series preference is honored")
        choiceModel.selectSeries(nil)
        precondition(choiceModel.liveTranscriptionEnabled, "Clearing a series restores automatic transcription")
        choiceModel.selectSeries(MeetingSeries(id: UUID(), title: "Default series", participants: []))
        precondition(choiceModel.liveTranscriptionEnabled, "Series without a preference default to automatic transcription")
        choiceModel.selectSeries(nil)
        await choiceModel.prepareInitialLiveModels()
        precondition(choiceModel.initialLiveModelID == "local" && choiceModel.initialLiveSelection == .appDefault)
        choiceModel.chooseInitialLiveModel(nil)
        choiceModel.useInheritedLanguages(false)
        choiceModel.chooseLanguages(["ru-RU"])
        await choiceModel.start(sources: sources)
        precondition(receivedSelection == .model(nil), "The per-recording choice must reach session creation")
        precondition(choiceModel.initialLiveSelection == .appDefault, "A per-recording choice must not carry into the next recording")
        precondition(choiceModel.languageOverride == nil, "A per-recording language choice must not carry into the next recording")
        let choiceID = choiceModel.meetingID
        await choiceModel.stop()
        await Task.yield()
        await choiceModel.refresh()
        await Task.yield()
        precondition(processedMeetings == [choiceID!], "Final processing starts once without requiring a visible view")
        precondition(choiceModel.automaticProcessingFailed, "Automatic processing errors remain visible")
        precondition(choiceModel.automaticProcessingResults[choiceID!]?.transcriptionStarted == false && choiceModel.automaticProcessingResults[choiceID!]?.speakersStarted == true, "The meeting retains separate startup outcomes")
        choiceModel.dismissAutomaticProcessingFailure()
        precondition(!choiceModel.automaticProcessingFailed)
        precondition(choiceModel.automaticProcessingResults[choiceID!]?.transcriptionStarted == false, "Dismissing the alert must not hide the meeting's failure")
        let unavailableSegment = FakeSegment(mic: mic, app: app, end: 1, hold: false)
        let unavailableModel = RecordingSessionModel(loadInitialLiveModels: {
            throw CocoaError(.fileReadUnknown)
        }, makeSession: { _, _, _, _, _, selection, _ in
            precondition(selection == .appDefault)
            return RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: FakeFactory([unavailableSegment]), journal: FakeJournal()))
        })
        await unavailableModel.prepareInitialLiveModels()
        precondition(unavailableModel.initialLiveModelsError != nil)
        await unavailableModel.start(sources: sources)
        precondition(unavailableModel.state == .recording, "Model discovery failure must not prevent capture")
        await unavailableModel.stop()
        let second = FakeSegment(mic: mic, app: app, end: 2, hold: false)
        let factory = FakeFactory([first, second]), journal = FakeJournal()
        var creations = 0
        let model = RecordingSessionModel { _, _, _ in
            creations += 1
            return RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                                          coordinator: RecordingSessionCoordinator(factory: factory, journal: journal))
        }
        let start = Task { await model.start(sources: sources) }
        await first.waitUntilEntered()
        precondition(model.busy && model.sourceSelectionLocked && model.menuStatus == "Starting recording")
        await model.start(sources: sources)
        precondition(creations == 1, "Rapid starts must not create duplicate meetings")
        await first.release(); await start.value
        precondition(model.state == .recording && !model.busy)
        precondition(model.tracks[mic]?.diagnostics.level == 0.25 && model.tracks[mic]?.diagnostics.receivedAudio == true)
        precondition(model.tracks[app]?.writerFailed == true)
        await model.pause()
        precondition(model.state == .paused && model.elapsed == 1 && model.sourceSelectionLocked)
        await model.resume()
        precondition(model.state == .recording)
        await model.stop()
        precondition(model.state == .finished && model.elapsed == 2 && !model.sourceSelectionLocked)
        let held = FakeSegment(mic: mic, app: app, end: 1, hold: true)
        let interrupted = RecordingSessionModel { _, _, _ in
            RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: FakeFactory([held]), journal: FakeJournal()))
        }
        let interruptedStart = Task { await interrupted.start(sources: sources) }
        await held.waitUntilEntered()
        await interrupted.systemInterruption()
        await held.release()
        await interruptedStart.value
        precondition(interrupted.state == .finished && !interrupted.systemSessionActive)
        await interrupted.resume()
        precondition(interrupted.state == .finished)
        interrupted.systemSessionBecameActive()
        precondition(interrupted.state == .finished && interrupted.systemSessionActive)
        let retrySegment = RetrySegment(mic: mic, app: app)
        let retryModel = RecordingSessionModel { _, _, _ in
            RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: RetryFactory(segment: retrySegment), journal: FakeJournal()))
        }
        await retryModel.start(sources: sources)
        await retryModel.prepareForTermination()
        let retryFinishes = await retrySegment.finishes
        precondition(retryModel.state == .finished && retryFinishes == 2, "Shutdown retries transient cleanup")

        let creationGate = CreationGate(), creationJournal = FakeJournal()
        let creationFactory = FakeFactory([])
        let interruptedCreation = RecordingSessionModel { _, _, _ in
            await creationGate.hold()
            return RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: creationFactory, journal: creationJournal))
        }
        let creating = Task { await interruptedCreation.start(sources: sources) }
        await creationGate.waitUntilEntered()
        await interruptedCreation.systemInterruption()
        await creationGate.release()
        await creating.value
        precondition(interruptedCreation.state == .failed && !interruptedCreation.systemSessionActive)
        precondition(interruptedCreation.errorMessage?.contains("cancelled") == true)

        let lifecycleSegment = FakeSegment(mic: mic, app: app, end: 1, hold: false)
        let lifecycleModel = RecordingSessionModel { _, _, _ in
            RecordingSessionHandle(meetingID: UUID(), microphoneID: mic, applicationID: app,
                coordinator: RecordingSessionCoordinator(factory: FakeFactory([lifecycleSegment]), journal: FakeJournal()))
        }
        let lifecycle = MacRecordingLifecycle(model: lifecycleModel)
        await lifecycleModel.start(sources: sources)
        precondition(lifecycleModel.state == .recording)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: NSWorkspace.shared)
        try await Task.sleep(for: .milliseconds(100))
        precondition(lifecycleModel.state == .recording, "Display sleep alone must not stop recording")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        for _ in 0..<100 where lifecycleModel.state != .finished { try await Task.sleep(for: .milliseconds(10)) }
        precondition(lifecycleModel.state == .finished && !lifecycleModel.systemSessionActive)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        for _ in 0..<100 where !lifecycleModel.systemSessionActive { try await Task.sleep(for: .milliseconds(10)) }
        precondition(lifecycleModel.systemSessionActive && lifecycleModel.state == .finished)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: NSWorkspace.shared)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: NSWorkspace.shared)
        try await Task.sleep(for: .milliseconds(100))
        precondition(lifecycleModel.systemSessionActive && lifecycleModel.state == .finished,
                     "A delayed cleanup must not override a newer active event")
        withExtendedLifetime(lifecycle) {}
        weak var releasedLifecycle: MacRecordingLifecycle?
        do {
            var temporary: MacRecordingLifecycle? = MacRecordingLifecycle(model: lifecycleModel)
            releasedLifecycle = temporary
            temporary = nil
        }
        precondition(releasedLifecycle == nil, "Lifecycle observers must not retain their owner")
        print("Recording session model checks passed")
    }
}
