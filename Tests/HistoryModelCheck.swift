import Foundation

actor DeferredHistoryRepository: MeetingRepository {
    private var callCount = 0
    private var first: CheckedContinuation<[Meeting], any Error>?
    private var firstRequested: CheckedContinuation<Void, Never>?
    let old = Meeting(id: UUID(), title: "Old", createdAt: .now)
    let current = Meeting(id: UUID(), title: "Current", createdAt: .now)

    func list() async throws -> [Meeting] {
        callCount += 1
        if callCount == 1 {
            return try await withCheckedThrowingContinuation { continuation in
                first = continuation
                firstRequested?.resume()
                firstRequested = nil
            }
        }
        return [current]
    }
    func waitForFirst() async {
        if first != nil { return }
        await withCheckedContinuation { firstRequested = $0 }
    }
    func releaseFirst() { first?.resume(returning: [old]); first = nil }
}

private actor SuspendedHistoryRepository: MeetingRepository {
    let target = Meeting(id: UUID(), title: "Delete", createdAt: .now)
    let survivor = Meeting(id: UUID(), title: "Keep", createdAt: .now.addingTimeInterval(-60))
    private(set) var reads = 0
    private var pending: CheckedContinuation<[Meeting], any Error>?
    private var requested: CheckedContinuation<Void, Never>?

    func list() async throws -> [Meeting] {
        reads += 1
        if reads == 1 { return [target, survivor] }
        return try await withCheckedThrowingContinuation {
            pending = $0
            requested?.resume()
            requested = nil
        }
    }
    func waitForRead() async {
        if pending != nil { return }
        await withCheckedContinuation { requested = $0 }
    }
    func finishRead(with meetings: [Meeting]) {
        pending?.resume(returning: meetings)
        pending = nil
    }
}

@main struct HistoryModelCheck {
    @MainActor static func main() async throws {
        let repository = DeferredHistoryRepository()
        let model = HistoryModel(loadHistory: LoadMeetingHistory(repository: repository))
        let first = Task { await model.load() }
        await repository.waitForFirst()
        await model.load()
        await repository.releaseFirst()
        await first.value
        guard case .loaded(let meetings) = model.state else { fatalError("History did not load") }
        precondition(meetings.map(\.title) == ["Current"], "A stale load replaced newer history")
        let retry = await model.retry(meetingID: UUID(), jobID: UUID())
        guard case .unavailable = retry else { fatalError("An unconfigured engine must report unavailable") }
        let missingAssets = HistoryModel(loadHistory: LoadMeetingHistory(repository: repository), retryProcessing: { _, _ in throw TranscriptionError.assetsMissing })
        guard case .assetsMissing = await missingAssets.retry(meetingID: UUID(), jobID: UUID()) else { fatalError("Missing assets not explained") }
        let badLanguage = HistoryModel(loadHistory: LoadMeetingHistory(repository: repository), retryProcessing: { _, _ in throw TranscriptionError.unsupportedLanguage })
        guard case .unsupportedLanguage = await badLanguage.retry(meetingID: UUID(), jobID: UUID()) else { fatalError("Unsupported language not explained") }
        let active = HistoryModel(loadHistory: LoadMeetingHistory(repository: repository), deleteMeeting: { _ in throw MeetingDeletionError.activeRecording })
        let activeResult = await active.delete(id: UUID())
        precondition(activeResult == .activeRecording)
        let shared = HistoryModel(loadHistory: LoadMeetingHistory(repository: repository), deleteMeeting: { _ in throw MeetingDeletionError.sharedAudio })
        let sharedResult = await shared.delete(id: UUID())
        precondition(sharedResult == .sharedAudio)
        await checkRenameKeepsHistoryLoaded()
        let deletionRepository = SuspendedHistoryRepository()
        let deletionModel = HistoryModel(loadHistory: LoadMeetingHistory(repository: deletionRepository), deleteMeeting: { _ in })
        await deletionModel.load()
        let staleRead = Task { await deletionModel.load(silently: true) }
        await deletionRepository.waitForRead()
        let targetID = deletionRepository.target.id
        let survivorID = deletionRepository.survivor.id
        let deletionResult = await deletionModel.delete(id: targetID)
        precondition(deletionResult == .deleted)
        guard case .loaded(let survivors) = deletionModel.state else {
            fatalError("Deleting one recording cleared loaded history")
        }
        precondition(survivors.map(\.id) == [survivorID], "Deletion changed unrelated rows")
        let reads = await deletionRepository.reads
        precondition(reads == 2, "Deletion unnecessarily reloaded the entire history")
        await deletionRepository.finishRead(with: [deletionRepository.target, deletionRepository.survivor])
        await staleRead.value
        guard case .loaded(let afterStaleRead) = deletionModel.state else { fatalError("History disappeared") }
        precondition(afterStaleRead.map(\.id) == [survivorID], "An older read restored a deleted recording")
        let finalResult = await deletionModel.delete(id: survivorID)
        precondition(finalResult == .deleted)
        guard case .loaded(let empty) = deletionModel.state, empty.isEmpty else {
            fatalError("Deleting the last recording should keep loaded empty history")
        }
        print("History model checks passed")
    }

    @MainActor private static func checkRenameKeepsHistoryLoaded() async {
        let repository = SuspendedHistoryRepository()
        let model = HistoryModel(loadHistory: LoadMeetingHistory(repository: repository), renameMeeting: { _, _ in })
        await model.load()

        let target = repository.target
        let survivor = repository.survivor
        let rename = Task { await model.rename(id: target.id, title: " Renamed ") }
        await repository.waitForRead()
        guard case .loaded(let current) = model.state else { fatalError("Renaming cleared loaded history") }
        precondition(current == [target, survivor])

        var renamed = target
        renamed.title = "Renamed"
        await repository.finishRead(with: [renamed, survivor])
        let saved = await rename.value
        precondition(saved)
        guard case .loaded(let refreshed) = model.state else { fatalError("History disappeared after renaming") }
        precondition(refreshed == [renamed, survivor], "Rename changed unrelated rows or missed the saved title")
    }
}
