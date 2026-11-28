import Foundation

enum MeetingHistoryStatus: String, CaseIterable, Identifiable {
    case recording, processing, interrupted, failed, ready
    var id: Self { self }
    var label: String {
        switch self {
        case .recording: "Recording or paused"
        case .processing: "Processing"
        case .interrupted: "Interrupted"
        case .failed: "Needs attention"
        case .ready: "Ready"
        }
    }

    static func forMeeting(_ meeting: Meeting) -> Self {
        if let session = meeting.recordingSession, session.state == .recording || session.state == .paused { return .recording }
        if meeting.recordingRecovery != nil { return .interrupted }
        if let job = meeting.jobs.last {
            if job.state == .queued || job.state == .running { return .processing }
            if job.state == .failed { return .failed }
        }
        if meeting.recordingSession?.state == .failed { return .failed }
        return .ready
    }
}

/// Search intentionally covers titles only; transcript content is not searched.
struct MeetingHistoryQuery {
    var text = ""
    var status: MeetingHistoryStatus? = nil

    func apply(to meetings: [Meeting]) -> [Meeting] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return meetings.filter { meeting in
            (term.isEmpty || meeting.title.localizedCaseInsensitiveContains(term)) &&
            (status == nil || MeetingHistoryStatus.forMeeting(meeting) == status)
        }.sorted { left, right in
            left.createdAt == right.createdAt ? left.id.uuidString < right.id.uuidString : left.createdAt > right.createdAt
        }
    }
}
