import Foundation

struct LoadMeetingHistory {
    private let repository: any MeetingRepository
    private let prepare: @MainActor () async throws -> Void

    init(repository: any MeetingRepository, prepare: @escaping @MainActor () async throws -> Void = {}) {
        self.repository = repository
        self.prepare = prepare
    }

    func callAsFunction() async throws -> [Meeting] {
        try await prepare()
        return try await repository.list().sorted { $0.createdAt > $1.createdAt }
    }

    func changes() async -> AsyncStream<Void> { await repository.changes() }
}
