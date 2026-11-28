import Foundation

struct RenameMeeting {
    let store: any MeetingEditingStore
    let prepare: @MainActor () async throws -> Void

    init(store: any MeetingEditingStore, prepare: @escaping @MainActor () async throws -> Void = {}) {
        self.store = store
        self.prepare = prepare
    }

    func callAsFunction(id: UUID, title: String) async throws {
        try await prepare()
        try await store.renameMeeting(id: id, title: title)
    }
}
