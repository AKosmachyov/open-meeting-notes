import Foundation

private struct FakeRepository: MeetingRepository {
    let values: [Meeting]
    func list() async throws -> [Meeting] { values }
}

@main struct HistoryUseCaseCheck {
    static func main() async throws {
        let older = Meeting(id: UUID(), title: "Older", createdAt: Date(timeIntervalSince1970: 1))
        let newer = Meeting(id: UUID(), title: "Newer", createdAt: Date(timeIntervalSince1970: 2))
        let result = try await LoadMeetingHistory(repository: FakeRepository(values: [older, newer]))()
        precondition(result == [newer, older], "History must be newest first")
        print("History use case fake repository check passed")
    }
}
