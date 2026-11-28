import SwiftUI

struct AudioTrimView: View {
    let meeting: Meeting
    let apply: (UUID?, UUID, AudioRange?) async -> Bool
    @State private var start = 0.0
    @State private var end = 0.0
    @State private var busy = false
    @State private var message: String?
    private var duration: Double { max(meeting.recordingSession?.activeDuration ?? 0, meeting.audio.flatMap(\.chunks).map(\.originalRange.end).max() ?? 0) }
    var body: some View {
        if let audioID = meeting.audioRevisionID, duration > 0 {
            Section("Trim start and end") {
                Text("Original audio is kept. Times below refer to the original recording.").font(.caption).foregroundStyle(.secondary)
                if meeting.jobs.contains(where: { $0.state == .queued || $0.state == .running }) || (meeting.diarizationJobs ?? []).contains(where: { $0.state == .queued || $0.state == .running }) {
                    Text("Changing the selection stops current processing.").foregroundStyle(.secondary)
                }
                LabeledContent("Original duration", value: format(duration))
                LabeledContent("Active selection", value: meeting.activeRange.map { "\(format($0.start))–\(format($0.end))" } ?? "Full original")
                HStack {
                    Text("Start")
                    Slider(value: $start, in: 0...duration).accessibilityLabel("Trim start")
                    TextField("Start seconds", value: $start, format: .number.precision(.fractionLength(2))).frame(width: 85)
                }
                HStack {
                    Text("End")
                    Slider(value: $end, in: 0...duration).accessibilityLabel("Trim end")
                    TextField("End seconds", value: $end, format: .number.precision(.fractionLength(2))).frame(width: 85)
                }
                HStack {
                    Button("Apply Trim") { save(audioID, range: .init(start: start, end: end)) }
                        .buttonStyle(MeetingSettingsDoneStyle(fontSize: 12, horizontalPadding: 18))
                        .disabled(busy || !valid || recording)
                    Button("Restore Original") { save(audioID, range: nil) }
                        .disabled(busy || meeting.activeRange == nil || recording)
                }
                if let message { Text(message).foregroundStyle(.orange) }
            }
            .task(id: meeting.audioSelection?.id) { start = meeting.activeRange?.start ?? 0; end = meeting.activeRange?.end ?? duration }
        }
    }
    private var recording: Bool { meeting.recordingSession?.state == .recording || meeting.recordingSession?.state == .paused }
    private var valid: Bool { start.isFinite && end.isFinite && start >= 0 && end > start && end <= duration }
    private func save(_ id: UUID, range: AudioRange?) {
        busy = true
        Task {
            let ok = await apply(meeting.audioSelection?.id, id, range)
            message = ok ? nil : "The selection could not be saved. Reload the meeting and try again."
            busy = false
        }
    }
    private func format(_ value: Double) -> String { String(format: "%.2f s", value) }
}
