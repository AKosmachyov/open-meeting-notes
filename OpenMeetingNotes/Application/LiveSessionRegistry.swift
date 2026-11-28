import Foundation

nonisolated struct LiveModelOption: Identifiable, Sendable {
    let modelID: String?
    let name: String
    let detail: String
    var id: String { modelID ?? "__apple_speech__" }
}
nonisolated enum InitialLiveModelSelection: Equatable, Sendable {
    case appDefault
    case model(String?)
}
nonisolated struct InitialLiveModelChoices: Sendable {
    let options: [LiveModelOption]
    let defaultModelID: String?
}
nonisolated struct LiveSessionStatus: Sendable {
    let tracks: [UUID: LiveTranscriptionSnapshot]
    let earlierGapCount: Int
    let storageUnavailable: Bool
    let selectedModelID: String?
    let partialSwitch: Bool
    var speakerTracks: [UUID: LiveSpeakerSnapshot] = [:]
}

/// Retains all source switchboards across pause/resume, including unfinished
/// finalization, without delaying capture transitions.
actor LiveSessionRegistry {
    enum SwitchError: Error { case unavailable, noActiveSession, superseded, partial }
    private var groups: [[UUID: LiveSourceSwitchboard]] = []
    private var speakerGroups: [[UUID: LiveSpeakerCoordinator]] = []
    private var unavailable = false
    private var generation: UInt64 = 0
    private var selectionSequence: UInt64 = 0
    private var partialSwitch = false
    private var selectedModelID: String?
    private var selectedEngine: (any LiveTranscribing)?
    private let resolve: (@Sendable (String?) async throws -> any LiveTranscribing)?
    private let loadOptions: (@Sendable () async throws -> [LiveModelOption])?

    init(initialID: String? = nil, initial: (any LiveTranscribing)? = nil,
         resolve: (@Sendable (String?) async throws -> any LiveTranscribing)? = nil,
         loadOptions: (@Sendable () async throws -> [LiveModelOption])? = nil) {
        selectedModelID = initialID; selectedEngine = initial; self.resolve = resolve; self.loadOptions = loadOptions
    }
    func add(_ tracks: [UUID: LiveSourceSwitchboard]) { groups.append(tracks) }
    func addSpeakers(_ tracks: [UUID: LiveSpeakerCoordinator]) { speakerGroups.append(tracks) }
    func markStorageUnavailable() { unavailable = true }
    func nextGeneration() -> UInt64 { generation += 1; return generation }
    func currentEngine(fallback: any LiveTranscribing) -> any LiveTranscribing { selectedEngine ?? fallback }
    func availableModels() async throws -> [LiveModelOption] {
        guard let loadOptions else { throw SwitchError.unavailable }
        let options = try await loadOptions()
        if let selectedModelID, !options.contains(where: { $0.modelID == selectedModelID }) { self.selectedModelID = nil }
        return options
    }
    func switchModel(to id: String?) async throws {
        guard let resolve, !unavailable else { throw SwitchError.unavailable }
        guard !groups.isEmpty else { throw SwitchError.noActiveSession }
        selectionSequence += 1
        let attempt = selectionSequence, groupCount = groups.count
        // Validate mode and installation before retiring the current engine.
        let engine = try await resolve(id)
        guard attempt == selectionSequence, groupCount == groups.count else { throw SwitchError.superseded }
        let targets = Array(groups[groupCount - 1].values)
        let outcomes = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for target in targets { group.addTask { await target.replace(with: engine) } }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        guard attempt == selectionSequence, groupCount == groups.count else { throw SwitchError.superseded }
        if outcomes.contains(true) { selectedModelID = id; selectedEngine = engine }
        partialSwitch = !outcomes.allSatisfy { $0 }
        if partialSwitch { throw SwitchError.partial }
    }
    func snapshot() async -> LiveSessionStatus {
        let recordedGroups = groups
        var current: [UUID: LiveTranscriptionSnapshot] = [:]
        var earlierGaps = 0
        for (index, group) in recordedGroups.enumerated() {
            for (id, board) in group {
                let status = await board.snapshot()
                if index == recordedGroups.count - 1 { current[id] = status }
                else { earlierGaps += status.gapCount }
            }
        }
        var speakers: [UUID: LiveSpeakerSnapshot] = [:]
        if let group = speakerGroups.last {
            for (id, monitor) in group { speakers[id] = await monitor.snapshot() }
        }
        return LiveSessionStatus(tracks: current, earlierGapCount: earlierGaps, storageUnavailable: unavailable, selectedModelID: selectedModelID, partialSwitch: partialSwitch, speakerTracks: speakers)
    }

    /// Called only during app termination after capture has stopped. The app
    /// delegate retains its existing timeout if a provider cannot drain.
    func waitUntilFinished() async {
        for group in groups { for board in group.values { await board.waitUntilFinished() } }
        for group in speakerGroups { for speaker in group.values { await speaker.waitUntilFinished() } }
    }
}

nonisolated struct LiveRecordingConfiguration: Sendable {
    let store: any GenerationAwareLiveTranscriptStore
    let registry: LiveSessionRegistry
    let transcriber: any LiveTranscribing
    let options: TranscriptionOptions
}

nonisolated struct DeferredLiveTranscriber: LiveTranscribing {
    let resolve: @Sendable () async throws -> any LiveTranscribing
    func capabilities() async -> TranscriptionCapabilities {
        do { return await (try await resolve()).capabilities() }
        catch { return .init(modes: [.live], supportsDiarization: false, languages: .unknown, languageRestriction: .unsupported, worksOffline: nil, checkpoint: .none, availability: .unavailable) }
    }
    func start(_ request: LiveTranscriptionRequest) async throws -> any LiveTranscriptionSession {
        try await (try await resolve()).start(request)
    }
}

/// Live speaker IDs are anonymous and only comparable inside one window.
nonisolated enum LiveSpeakerState: Equatable, Sendable { case loading, active, delayed, unavailable, finished }
nonisolated struct LiveSpeakerWindow: Sendable {
    let range: AudioRange
    let turns: [SpeakerTurn]
}
nonisolated struct LiveSpeakerSnapshot: Sendable {
    let state: LiveSpeakerState
    let windows: [LiveSpeakerWindow]
    let droppedWindows: Int
}
/// Inference never runs in the capture callback or in the durable writer. The
/// oldest buffered blocks are kept; overflow and input gaps discard the current
/// window rather than pretending discontinuous audio is continuous.
actor LiveSpeakerCoordinator {
    nonisolated let input: AudioConsumerHandoff
    private let analyzer: any LiveSpeakerAnalyzing
    private let sourceID: UUID
    private let windowDuration: Double
    private var state: LiveSpeakerState = .loading
    private var windows: [LiveSpeakerWindow] = []
    private var droppedWindows = 0
    private var task: Task<Void, Never>?
    private var ended = false

    init(sourceID: UUID, analyzer: any LiveSpeakerAnalyzing, windowDuration: Double = 15, capacity: Int = 128) {
        precondition(windowDuration.isFinite && windowDuration > 0 && windowDuration <= 60)
        self.sourceID = sourceID; self.analyzer = analyzer; self.windowDuration = windowDuration
        input = AudioConsumerHandoff(capacity: capacity)
    }
    func start() {
        guard task == nil, !ended else { return }
        task = Task { await run() }
    }
    func end() {
        guard !ended else { return }
        ended = true
        input.finish()
    }
    func snapshot() -> LiveSpeakerSnapshot {
        .init(state: state, windows: windows, droppedWindows: droppedWindows)
    }
    func waitUntilFinished() async { await task?.value }
    private func run() async {
        guard await analyzer.available() else { state = .unavailable; input.finish(); return }
        state = .active
        var blocks: [RecordingAudioBlock] = []
        var lastEnd: Double?
        var observedDrops: UInt64 = 0
        for await block in input.stream {
            guard block.isValid, block.sourceID == sourceID else { continue }
            let dropped = input.droppedCount
            let formatChanged = blocks.first.map { $0.sampleRate != block.sampleRate || $0.channels != block.channels } ?? false
            if dropped != observedDrops || formatChanged || (lastEnd.map { abs(block.start - $0) > 2 / block.sampleRate } ?? false) {
                if dropped != observedDrops || !blocks.isEmpty { droppedWindows += 1 }
                blocks.removeAll(keepingCapacity: false)
                state = .delayed
                observedDrops = dropped
            }
            blocks.append(block)
            lastEnd = block.end
            guard let first = blocks.first, block.end - first.start >= windowDuration else { continue }
            let batch = blocks
            blocks = []
            do {
                let turns = try await analyzer.analyze(batch)
                let range = AudioRange(start: first.start, end: block.end)
                guard turns.allSatisfy({ $0.sourceID == sourceID && $0.originalRange.start.isFinite && $0.originalRange.end.isFinite && $0.originalRange.start >= range.start && $0.originalRange.end <= range.end && $0.originalRange.end > $0.originalRange.start }) else {
                    state = .unavailable; input.finish(); return
                }
                windows.append(.init(range: range, turns: turns))
                if windows.count > 120 { windows.removeFirst(windows.count - 120) }
                state = input.latestOfferedEnd - block.end > 2 ? .delayed : .active
            } catch {
                state = .unavailable; input.finish(); return
            }
        }
        if state != .unavailable { state = .finished }
    }
}

/// Speaker analysis is downstream and never delays stopping the audio writers.
struct SpeakerRecordingSessionSegment: RecordingSessionSegment {
    let recording: any RecordingSessionSegment
    let speakers: [UUID: LiveSpeakerCoordinator]
    let analyzer: (any LiveSpeakerAnalyzing)?
    func begin() async throws -> [UUID: RecordingTrackOutcome] {
        for speaker in speakers.values { await speaker.start() }
        do { return try await recording.begin() }
        catch {
            for speaker in speakers.values { await speaker.end() }
            Task { for speaker in speakers.values { await speaker.waitUntilFinished() }; await analyzer?.close() }
            throw error
        }
    }
    func finish() async throws -> [UUID: RecordingTrackStatus] {
        let result = try await recording.finish()
        for (id, status) in result where status.end != nil {
            if let speaker = speakers[id] { Task { await speaker.end() } }
        }
        if speakers.keys.allSatisfy({ result[$0]?.end != nil }) {
            Task {
                for speaker in speakers.values { await speaker.end() }
                for speaker in speakers.values { await speaker.waitUntilFinished() }
                await analyzer?.close()
            }
        }
        return result
    }
    func currentActiveTime() async -> Double? { await recording.currentActiveTime() }
    func currentStatus() async -> [UUID: RecordingTrackStatus] { await recording.currentStatus() }
}
