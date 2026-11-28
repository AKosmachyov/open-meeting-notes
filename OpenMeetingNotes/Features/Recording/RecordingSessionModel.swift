import Foundation
import Observation

struct AutomaticRecordingProcessingResult {
    let transcriptionStarted: Bool
    let speakersStarted: Bool
    var failureMessage: String? {
        switch (transcriptionStarted, speakersStarted) {
        case (true, true): nil
        case (false, true): "Transcription could not start. Open Meeting Settings to check the model and retry."
        case (true, false): "Transcription started, but speaker identification could not start. Check the speaker model in Settings."
        case (false, false): "Transcription and speaker identification could not start. Open Meeting Settings to check the models and retry."
        }
    }
}

/// Start both post-recording jobs independently, using the first (preferred)
/// available file model rather than assuming Apple Speech is the default.
@MainActor func startAutomaticRecordingProcessing(
    models: () async throws -> [LiveModelOption],
    transcribe: (String?) async -> Bool,
    speakers: () async -> Bool
) async -> AutomaticRecordingProcessingResult {
    async let speakerResult = speakers()
    let transcriptionStarted: Bool
    do {
        var started = false
        for model in try await models() {
            if await transcribe(model.modelID) { started = true; break }
        }
        transcriptionStarted = started
    } catch { transcriptionStarted = false }
    let speakersStarted = await speakerResult
    return .init(transcriptionStarted: transcriptionStarted, speakersStarted: speakersStarted)
}

/// Presentation owns one active session even when its view is not visible.
@MainActor @Observable
final class RecordingSessionModel {
    typealias MakeSession = @MainActor (String, String, String) async throws -> RecordingSessionHandle
    private let makeSession: @MainActor (String, String, String, Bool, UUID?, InitialLiveModelSelection, [String]?) async throws -> RecordingSessionHandle
    private let loadInitialLiveModels: (@MainActor () async throws -> InitialLiveModelChoices)?
    private var loadLanguageDefaults: @MainActor () -> [String] = { [] }
    private var seriesLanguages: [String]?
    private(set) var inheritedLanguages: [String] = []
    func refreshInheritedLanguages() { inheritedLanguages = seriesLanguages ?? loadLanguageDefaults() }
    private var onFinished: (@MainActor (UUID) async -> AutomaticRecordingProcessingResult)?
    private var processingStartedFor: Set<UUID> = []
    private(set) var startingProcessingIDs: Set<UUID> = []
    private(set) var automaticProcessingResults: [UUID: AutomaticRecordingProcessingResult] = [:]
    private var terminating = false
    private(set) var automaticProcessingMessage: String?
    var automaticProcessingFailed: Bool { automaticProcessingMessage != nil }
    private var handle: RecordingSessionHandle?
    var meetingID: UUID? { handle?.meetingID }
    private var refreshGeneration = 0
    private var interruptionGeneration = 0
    private(set) var systemSessionActive = true
    private(set) var state: RecordingSessionState = .idle
    private(set) var elapsed: Double = 0
    private(set) var tracks: [UUID: RecordingTrackStatus] = [:]
    private(set) var incompleteSourceIDs: Set<UUID> = []
    private(set) var microphoneID: UUID?
    private(set) var applicationID: UUID?
    private(set) var busy = false
    private var transitionStatus: String?
    private(set) var preparingToStart = false
    private(set) var errorMessage: String?
    var title = "Meeting"
    var liveTranscriptionEnabled = true
    private(set) var languageOverride: [String]?
    private(set) var selectedSeriesID: UUID?
    private(set) var liveStatus: LiveSessionStatus?
    private(set) var liveOptions: [LiveModelOption] = []
    private(set) var liveOptionsError: String?
    private(set) var switchingLiveModel = false
    private(set) var initialLiveModels: [LiveModelOption] = []
    private(set) var initialLiveSelection: InitialLiveModelSelection = .appDefault
    private(set) var initialLiveDefaultID: String?
    private(set) var initialLiveModelsLoading = false
    private(set) var initialLiveModelsError: String?

    init(makeSession: @escaping MakeSession) { self.loadInitialLiveModels = nil; self.makeSession = { title, microphone, application, _, _, _, _ in
        try await makeSession(title, microphone, application)
    } }
    init(makeSessionWithLive: @escaping @MainActor (String, String, String, Bool) async throws -> RecordingSessionHandle) {
        self.loadInitialLiveModels = nil
        self.makeSession = { title, microphone, application, live, _, _, _ in try await makeSessionWithLive(title, microphone, application, live) }
    }
    init(makeSessionWithSeries: @escaping @MainActor (String, String, String, Bool, UUID?) async throws -> RecordingSessionHandle) {
        self.loadInitialLiveModels = nil
        self.makeSession = { title, microphone, application, live, series, _, _ in try await makeSessionWithSeries(title, microphone, application, live, series) }
    }
    init(loadInitialLiveModels: @escaping @MainActor () async throws -> InitialLiveModelChoices,
         loadLanguageDefaults: @escaping @MainActor () -> [String] = { [] },
         makeSession: @escaping @MainActor (String, String, String, Bool, UUID?, InitialLiveModelSelection, [String]?) async throws -> RecordingSessionHandle,
         onFinished: (@MainActor (UUID) async -> AutomaticRecordingProcessingResult)? = nil) {
        self.loadInitialLiveModels = loadInitialLiveModels; self.makeSession = makeSession; self.onFinished = onFinished
        self.loadLanguageDefaults = loadLanguageDefaults
        refreshInheritedLanguages()
    }
    func dismissAutomaticProcessingFailure() { automaticProcessingMessage = nil }
    func dismissError() { errorMessage = nil }
    var initialLiveModelID: String? {
        switch initialLiveSelection { case .appDefault: initialLiveDefaultID; case .model(let id): id }
    }
    func prepareInitialLiveModels() async {
        guard let loadInitialLiveModels, !initialLiveModelsLoading, !sourceSelectionLocked else { return }
        initialLiveModelsLoading = true; defer { initialLiveModelsLoading = false }
        do {
            let choices = try await loadInitialLiveModels()
            guard !sourceSelectionLocked else { return }
            initialLiveModels = choices.options
            initialLiveDefaultID = choices.options.contains(where: { $0.modelID == choices.defaultModelID }) ? choices.defaultModelID : nil
            if case .model(let id) = initialLiveSelection, !choices.options.contains(where: { $0.modelID == id }) {
                initialLiveSelection = .appDefault
                initialLiveModelsError = "The chosen model is unavailable. The app default will be used."
            } else { initialLiveModelsError = nil }
        } catch { initialLiveModelsError = "Live models could not be loaded. Recording can still start with the app default." }
    }
    func chooseInitialLiveModel(_ id: String?) {
        guard !sourceSelectionLocked, initialLiveModels.contains(where: { $0.modelID == id }) else { return }
        initialLiveSelection = .model(id); initialLiveModelsError = nil
    }
    func selectSeries(_ series: MeetingSeries?) {
        guard !sourceSelectionLocked else { return }
        selectedSeriesID = series?.id
        seriesLanguages = series?.preferredLanguages
        refreshInheritedLanguages()
        languageOverride = nil
        if let series { title = series.title }
        liveTranscriptionEnabled = series?.liveTranscriptionEnabled ?? true
    }

    func useInheritedLanguages(_ inherited: Bool) {
        guard !sourceSelectionLocked else { return }
        refreshInheritedLanguages()
        languageOverride = inherited ? nil : (languageOverride ?? inheritedLanguages)
    }

    func chooseLanguages(_ languages: [String]) {
        guard !sourceSelectionLocked, languageOverride != nil,
              let validated = try? LanguagePreferences(languages) else { return }
        languageOverride = validated.identifiers
    }

    var sourceSelectionLocked: Bool {
        busy || ![RecordingSessionState.idle, .finished, .failed].contains(state)
    }

    var canChangeCaptureSources: Bool {
        !busy && ([.idle, .finished, .failed].contains(state) ||
            ((state == .recording || state == .paused) && handle?.sources != nil))
    }

    /// Stop the current segment before changing its capture devices. If the
    /// new source cannot start, the meeting remains paused for a safe retry.
    func changeCaptureSources(microphone: String? = nil, application: String? = nil) async -> Bool {
        guard !busy, systemSessionActive, let handle, let sources = handle.sources,
              state == .recording || state == .paused else { return false }
        busy = true; errorMessage = nil
        defer { busy = false }
        let current = await sources.get()
        let nextMicrophone = microphone ?? current.microphone
        let nextApplication = application ?? current.application
        if nextMicrophone == current.microphone && nextApplication == current.application { return true }
        let wasRecording = state == .recording
        if wasRecording {
            do { try await handle.coordinator.pause() }
            catch { errorMessage = "Could not pause recording to change sources. Retry cleanup."; await refresh(); return false }
            let paused = await handle.coordinator.snapshot()
            guard paused.state == .paused else { errorMessage = "Could not pause recording to change sources. Retry cleanup."; await refresh(); return false }
        }
        guard systemSessionActive else { await refresh(); return false }
        await sources.set(microphone: nextMicrophone, application: nextApplication)
        if wasRecording {
            do {
                try await handle.coordinator.resume()
                let resumed = await handle.coordinator.snapshot()
                if resumed.outcomes.values.contains(.startFailed) {
                    try await handle.coordinator.pause()
                    errorMessage = "Recording is paused because a selected source could not start. Choose another source and continue."
                }
            } catch { errorMessage = "Recording could not continue with the selected sources. Check the source or retry cleanup." }
        }
        await refresh()
        return true
    }

    nonisolated static let allSystemAudio = "__all_system_audio__"

    func start(sources: CaptureSourcesModel, allSystemAudio: Bool = false) async {
        guard systemSessionActive, !busy, !sourceSelectionLocked,
              sources.microphoneAccess == .authorized,
              let microphone = sources.selectedMicrophoneID else { return }
        guard let application = allSystemAudio ? Self.allSystemAudio : sources.selectedApplicationID else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { errorMessage = "Enter a meeting title."; return }
        busy = true
        preparingToStart = true
        errorMessage = nil
        let generation = interruptionGeneration
        defer { preparingToStart = false; busy = false }
        await sources.stopAllMonitoring()
        guard generation == interruptionGeneration, systemSessionActive,
              !sources.monitoring, !sources.startingMonitor, !sources.processMonitoring, !sources.startingProcessMonitor,
              sources.stoppingMonitorCount == 0, sources.stoppingProcessMonitorCount == 0,
              sources.microphoneAccess == .authorized, sources.selectedMicrophoneID == microphone,
              (allSystemAudio || sources.selectedApplicationID == application) else {
            errorMessage = "Stop the input checks before recording."
            return
        }
        do {
            liveStatus = nil
            liveOptions = []
            liveOptionsError = nil
            let newHandle = try await makeSession(trimmed, microphone, application, liveTranscriptionEnabled, selectedSeriesID, initialLiveSelection, languageOverride)
            handle = newHandle
            microphoneID = newHandle.microphoneID
            applicationID = newHandle.applicationID
            guard generation == interruptionGeneration, systemSessionActive else {
                try await newHandle.coordinator.stopForSystemInterruption()
                errorMessage = "Recording was cancelled because the system session became inactive."
                await refresh()
                return
            }
            try await newHandle.coordinator.start()
            try await pauseIfSourceStartFailed(newHandle.coordinator)
            // A per-recording override must not silently become the next recording's default.
            initialLiveSelection = .appDefault
            languageOverride = nil
            if newHandle.live != nil { Task { await self.refreshLiveOptions() } }
        } catch RecordingPreparationError.storageInUse {
            errorMessage = "Another copy of Open Meeting Notes is using recordings. Close it and try again."
        } catch RecordingPreparationError.recoveryUnavailable {
            errorMessage = "Recordings could not be checked. Check storage access and try again."
        } catch {
            errorMessage = "Recording could not start. Check the selected sources and try again."
        }
        await refresh()
    }

    func refreshLiveOptions() async {
        guard let handle, let registry = handle.live else { return }
        let meetingID = handle.meetingID
        do {
            let options = try await registry.availableModels()
            guard self.handle?.meetingID == meetingID else { return }
            liveOptions = options; liveOptionsError = nil
        } catch {
            guard self.handle?.meetingID == meetingID else { return }
            liveOptionsError = "Available live models could not be loaded."
        }
    }
    func switchLiveModel(to id: String?) async {
        guard state == .recording, !switchingLiveModel, let handle, let registry = handle.live else { return }
        let meetingID = handle.meetingID
        switchingLiveModel = true; liveOptionsError = nil
        defer { switchingLiveModel = false }
        do { try await registry.switchModel(to: id); await refresh() }
        catch {
            guard self.handle?.meetingID == meetingID else { return }
            switch error as? TranscriptionError {
            case .assetsMissing: liveOptionsError = "This model or its language assets are not installed."
            case .unsupportedLanguage, .languageRestrictionUnsupported: liveOptionsError = "This model cannot use the selected meeting language settings."
            default: liveOptionsError = "The live model could not be switched. Recording continues."
            }
        }
    }

    /// Called for lock/session switch, system sleep, or shutdown. It bypasses
    /// the UI busy guard so an in-flight start cannot escape the request.
    func markSystemInactive() {
        interruptionGeneration += 1
        systemSessionActive = false
    }

    func systemInterruption() async {
        markSystemInactive()
        await finishSystemInterruption()
    }

    func finishSystemInterruption() async {
        guard let coordinator = handle?.coordinator else { return }
        do { try await coordinator.stopForSystemInterruption() }
        catch { errorMessage = "Recording could not finish after a system interruption. Retry cleanup." }
        await refresh()
    }

    func systemSessionBecameActive() { systemSessionActive = true }

    /// Best effort only: macOS can force termination without a callback.
    func prepareForTermination() async {
        terminating = true
        await systemInterruption()
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while ContinuousClock.now < deadline {
            await refresh()
            if !busy && state == .cleanupRequired, let coordinator = handle?.coordinator {
                // A source can fail to stop transiently. Retry the same segment;
                // never create another one during system shutdown.
                do { try await coordinator.retryCleanup() } catch { }
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            if !busy && ![RecordingSessionState.starting, .recording, .pausing, .paused, .resuming, .stopping].contains(state) {
                await handle?.live?.waitUntilFinished()
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        await refresh()
    }

    var menuStatus: String {
        if preparingToStart && [.idle, .finished, .failed].contains(state) { return "Starting recording" }
        if let transitionStatus { return transitionStatus }
        return switch state {
        case .idle: "Ready"
        case .starting: "Starting recording"
        case .recording: "Recording"
        case .pausing: "Pausing recording"
        case .paused: "Recording paused"
        case .resuming: "Continuing recording"
        case .stopping: "Saving recording"
        case .cleanupRequired: "Recording needs cleanup"
        case .finished: "Recording saved"
        case .failed: "Recording ended with an error"
        }
    }

    func pause() async { await perform("Recording could not pause. Retry cleanup.", status: "Pausing recording") { try await $0.pause() } }
    func resume() async {
        guard systemSessionActive else { return }
        await perform("Recording could not continue. Check the selected sources.", status: "Continuing recording") {
            try await $0.resume()
            try await self.pauseIfSourceStartFailed($0)
        }
    }
    func stop() async { await perform("Recording could not finish. Retry cleanup.", status: "Saving recording") { try await $0.stop() } }
    func retryCleanup() async { await perform("Cleanup is still incomplete. Try again.", status: "Finishing cleanup") { try await $0.retryCleanup() } }

    /// Pipeline startup reports failures per source instead of throwing. Do not
    /// present an advancing recording when either selected input never started.
    private func pauseIfSourceStartFailed(_ coordinator: RecordingSessionCoordinator) async throws {
        let snapshot = await coordinator.snapshot()
        guard snapshot.state == .recording, snapshot.outcomes.values.contains(.startFailed) else { return }
        errorMessage = "Recording is paused because a selected audio source could not start. Check the microphone and application audio sources, then continue."
        try await coordinator.pause()
    }

    private func perform(_ message: String, status: String, action: (RecordingSessionCoordinator) async throws -> Void) async {
        guard !busy, let coordinator = handle?.coordinator else { return }
        busy = true
        transitionStatus = status
        errorMessage = nil
        defer { transitionStatus = nil; busy = false }
        do { try await action(coordinator) } catch { errorMessage = message }
        await refresh()
    }

    func refresh() async {
        guard let coordinator = handle?.coordinator else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        let snapshot = await coordinator.snapshot()
        guard generation == refreshGeneration else { return }
        state = snapshot.state
        if !terminating, snapshot.state == .finished, let id = handle?.meetingID, let onFinished, processingStartedFor.insert(id).inserted {
            startingProcessingIDs.insert(id)
            Task {
                let result = await onFinished(id)
                self.automaticProcessingResults[id] = result
                self.startingProcessingIDs.remove(id)
                if let message = result.failureMessage { self.automaticProcessingMessage = message }
            }
        }
        elapsed = snapshot.elapsed
        tracks = snapshot.tracks
        incompleteSourceIDs = snapshot.incompleteSourceIDs
        let currentLive = await handle?.live?.snapshot()
        guard generation == refreshGeneration else { return }
        liveStatus = currentLive
        if snapshot.state == .cleanupRequired && errorMessage == nil {
            errorMessage = "A source or metadata could not finish. Retry cleanup."
        } else if snapshot.state == .failed && errorMessage == nil {
            errorMessage = "The recording ended with a storage or capture error. Available audio was preserved where possible."
        }
    }
}
