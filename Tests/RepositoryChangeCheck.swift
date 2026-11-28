import Foundation

@main struct RepositoryChangeCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root)
        let abstraction: any MeetingRepository = repository
        let first = await abstraction.changes()
        let second = await repository.changes()
        let meeting = Meeting(id: UUID(), title: "Original", createdAt: Date())
        try await repository.save(meeting)
        try await repository.renameMeeting(id: meeting.id, title: "Updated")
        var firstIterator = first.makeAsyncIterator()
        var secondIterator = second.makeAsyncIterator()
        guard await firstIterator.next() != nil, await secondIterator.next() != nil else {
            fatalError("Each subscriber must receive committed changes")
        }
        let loaded = try await repository.list()
        precondition(loaded.first?.title == "Updated", "A coalesced notification must expose the latest commit")

        let failed = LocalMeetingRepository(root: root.appendingPathComponent("failed"), writeData: { _, _ in throw CocoaError(.fileWriteUnknown) })
        let failedChanges = await failed.changes()
        do { try await failed.save(meeting); fatalError("Expected write failure") } catch {}
        let received = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = failedChanges.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask { try? await Task.sleep(for: .milliseconds(100)); return false }
            let result = await group.next()!
            group.cancelAll()
            return result
        }
        precondition(!received, "Failed writes must not publish changes")
        print("Repository change notifications check passed")
    }
}
