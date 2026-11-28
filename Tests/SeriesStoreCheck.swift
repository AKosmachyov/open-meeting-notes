import Foundation
@main struct SeriesStoreCheck {
    static func main() async throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/New_York")!
        func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
        }
        let spring = SeriesRecurrence(pattern: .daily, hour: 2, minute: 30, weekday: nil)
        let springNext = try spring.next(after: date(2026, 3, 7, 3, 0), calendar: calendar)!
        precondition(calendar.component(.day, from: springNext) == 8 && calendar.component(.hour, from: springNext) == 3 && calendar.component(.minute, from: springNext) == 0)
        let fall = SeriesRecurrence(pattern: .daily, hour: 1, minute: 30, weekday: nil)
        let first = try fall.next(after: date(2026, 10, 31, 2, 0), calendar: calendar)!
        let second = try fall.next(after: first, calendar: calendar)!
        precondition(calendar.component(.day, from: first) == 1 && calendar.component(.day, from: second) == 2)
        let weekdays = SeriesRecurrence(pattern: .weekdays, hour: 9, minute: 0, weekday: nil)
        let monday = try weekdays.next(after: date(2026, 10, 30, 10, 0), calendar: calendar)!
        precondition(calendar.component(.weekday, from: monday) == 2 && calendar.component(.day, from: monday) == 2)
        let weekly = SeriesRecurrence(pattern: .weekly, hour: 8, minute: 0, weekday: 4)
        let wednesday = try weekly.next(after: monday, calendar: calendar)!
        precondition(calendar.component(.weekday, from: wednesday) == 4)
        var tokyo = calendar; tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let local = try weekdays.next(after: monday, calendar: tokyo)!
        precondition(tokyo.component(.hour, from: local) == 9)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-series-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root), id = UUID(), one = UUID(), two = UUID()
        let person = Participant(id: UUID(), name: "Alex")
        let series = MeetingSeries(id: id, title: " Standup ", participants: [person], recurrence: weekdays, preferredLanguages: ["en-US"], liveTranscriptionEnabled: true)
        try await store.saveSeries(series)
        let source = AudioSource(id: UUID(), kind: "microphone", chunks: [])
        try await store.createOccurrence(seriesID: id, meetingID: one, audioRevisionID: UUID(), audio: [source])
        try await store.createOccurrence(seriesID: id, meetingID: two, audioRevisionID: UUID(), audio: [.init(id: UUID(), kind: "microphone", chunks: [])])
        let before = try await store.list()
        precondition(before.count == 2 && before.allSatisfy { $0.seriesID == id && $0.participants == [person] && $0.preferredLanguages == ["en-US"] && $0.title == "Standup" })
        precondition(before[0].audioRevisionID != before[1].audioRevisionID && before[0].audio[0].id != before[1].audio[0].id)
        let firstAudio = before.first(where: { $0.id == one })!.audioRevisionID!, job = UUID()
        try await store.enqueue(meetingID: one, job: ProcessingJob(id: job, state: .queued, inputRevisionID: firstAudio))
        try await store.start(meetingID: one, jobID: job)
        try await store.completeTranscript(meetingID: one, jobID: job, revision: .init(id: UUID(), sourceAudioRevisionID: firstAudio, originalRange: nil, text: "first only"))
        let independent = try await store.list()
        precondition(independent.first(where: { $0.id == one })?.transcriptRevisions.count == 1 && independent.first(where: { $0.id == two })?.transcriptRevisions.isEmpty == true)
        var renamed = series
        renamed.participants = [.init(id: person.id, name: "Alexander")]
        try await store.saveSeries(renamed)
        let three = UUID()
        try await store.createOccurrence(seriesID: id, meetingID: three, audioRevisionID: UUID(), audio: [.init(id: UUID(), kind: "microphone", chunks: [])], languageOverride: [])
        let afterRename = try await store.list()
        precondition(afterRename.first(where: { $0.id == one })?.participants == [person])
        precondition(afterRename.first(where: { $0.id == three })?.participants == renamed.participants)
        precondition(afterRename.first(where: { $0.id == three })?.preferredLanguages == [], "An occurrence can explicitly select the system language")
        let retainedSeries = try await store.listSeries()
        precondition(retainedSeries.first?.preferredLanguages == ["en-US"], "An occurrence override must not change the series")
        try await store.deleteSeries(id: id)
        let reopened = LocalMeetingRepository(root: root)
        let seriesAfter = try await reopened.listSeries(), meetingsAfter = try await reopened.list()
        precondition(seriesAfter.isEmpty && meetingsAfter.count == 3 && meetingsAfter.allSatisfy { $0.seriesID == id })
        precondition(meetingsAfter.first(where: { $0.id == one })?.participants == [person] && meetingsAfter.first(where: { $0.id == three })?.participants == renamed.participants)
        do { try await store.createOccurrence(seriesID: id, meetingID: UUID(), audioRevisionID: UUID(), audio: []); fatalError("deleted series started") } catch SeriesError.notFound {}
        print("Series recurrence and storage checks passed")
    }
}
