import Foundation

@main struct LiveTranscriptionNoticeCheck {
    static func main() {
        let meeting = UUID(), mic = UUID(), audio = UUID(), now = Date(timeIntervalSince1970: 100)
        var notice = LiveTranscriptionNotice()
        notice.update(meetingID: meeting, failedSources: [mic, audio], now: now)
        precondition(notice.visibleSources == [mic, audio])
        notice.update(meetingID: meeting, failedSources: [mic, audio], now: now.addingTimeInterval(7))
        precondition(notice.nextDeadline == now.addingTimeInterval(8))
        notice.expire(now: now.addingTimeInterval(8))
        precondition(notice.visibleSources.isEmpty)
        notice.update(meetingID: meeting, failedSources: [mic, audio], now: now.addingTimeInterval(20))
        precondition(notice.visibleSources.isEmpty)
        notice.update(meetingID: meeting, failedSources: [audio], now: now.addingTimeInterval(21))
        notice.update(meetingID: meeting, failedSources: [mic, audio], now: now.addingTimeInterval(22))
        precondition(notice.visibleSources == [mic])
        notice.dismiss()
        notice.update(meetingID: meeting, failedSources: [mic, audio], now: now.addingTimeInterval(23))
        precondition(notice.visibleSources.isEmpty)
        let otherMeeting = UUID()
        notice.update(meetingID: otherMeeting, failedSources: [audio], now: now.addingTimeInterval(24))
        precondition(notice.meetingID == otherMeeting && notice.visibleSources == [audio])
        precondition(notice.nextDeadline == now.addingTimeInterval(32))
        print("Live transcription notice checks passed")
    }
}
