import Foundation

/// A wall-clock schedule, interpreted in the Mac's current calendar/time zone.
/// This is informational: occurrences start only when the user starts recording.
nonisolated struct SeriesRecurrence: Codable, Equatable, Sendable {
    enum Pattern: String, Codable, CaseIterable, Sendable { case daily, weekdays, weekly }
    var pattern: Pattern
    var hour: Int
    var minute: Int
    /// Calendar weekday (1 = Sunday); required for weekly schedules.
    var weekday: Int?

    func validate() throws {
        guard (0...23).contains(hour), (0...59).contains(minute),
              pattern != .weekly || weekday.map({ (1...7).contains($0) }) == true else { throw SeriesError.invalidRecurrence }
    }
    func next(after date: Date, calendar: Calendar = .current) throws -> Date? {
        try validate()
        guard date.timeIntervalSinceReferenceDate.isFinite else { throw SeriesError.invalidRecurrence }
        var components = DateComponents(); components.hour = hour; components.minute = minute; components.second = 0
        if pattern == .weekly { components.weekday = weekday }
        var cursor = date
        // A weekday-only schedule may need to skip a weekend. Foundation's
        // nextTime policy moves a nonexistent local time to the first valid
        // time after the clock jump; the first occurrence wins a repeated hour.
        for _ in 0..<8 {
            guard let candidate = calendar.nextDate(after: cursor, matching: components,
                matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward) else { return nil }
            if pattern != .weekdays || (2...6).contains(calendar.component(.weekday, from: candidate)) { return candidate }
            cursor = candidate
        }
        return nil
    }
}
nonisolated enum SeriesError: Error, Equatable { case invalidTitle, invalidParticipant, invalidRecurrence, notFound }
nonisolated enum SeriesValidation {
    static func validate(_ series: MeetingSeries) throws {
        let title = series.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 200 else { throw SeriesError.invalidTitle }
        guard Set(series.participants.map(\.id)).count == series.participants.count,
              series.participants.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.name.count <= 200 }) else { throw SeriesError.invalidParticipant }
        try series.recurrence?.validate()
        _ = try series.preferredLanguages.map { try LanguagePreferences($0) }
    }
}
protocol MeetingSeriesStore: Sendable {
    func listSeries() async throws -> [MeetingSeries]
    func saveSeries(_ series: MeetingSeries) async throws
    func deleteSeries(id: UUID) async throws
    func createOccurrence(seriesID: UUID, meetingID: UUID, audioRevisionID: UUID, audio: [AudioSource]) async throws
}
