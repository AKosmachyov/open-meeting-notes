import SwiftUI

/// Editing is based on a specific immutable revision; a concurrent replacement
/// is rejected while the user's draft remains available to copy or retry.
struct TranscriptRevisionView: View {
    private struct ResolutionInput: Equatable {
        let revision: TranscriptRevision?
        let revisions: [TranscriptRevision]
        let audioID: UUID?
    }
    let meeting: Meeting
    var saveEdit: (UUID, TranscriptEdit) async -> HistoryModel.TranscriptEditResult
    var playback: PlaybackModel? = nil
    @State private var selectedID: UUID? = nil // nil follows the active revision
    @State private var editingRevision: TranscriptRevision?
    @State private var drafts: [String] = []
    @State private var wholeDraft = ""
    @State private var saving = false
    @State private var message: String?
    @State private var cachedInput: ResolutionInput?
    @State private var cachedSegments: [TimedTranscriptSegment] = []

    private var selected: TranscriptRevision? {
        selectedID.flatMap { id in meeting.transcriptRevisions.first { $0.id == id } } ?? meeting.transcriptRevisions.last
    }
    private var resolutionInput: ResolutionInput {
        ResolutionInput(revision: editingRevision ?? selected, revisions: meeting.transcriptRevisions, audioID: meeting.audioRevisionID)
    }

    var body: some View {
        Section("Transcript") {
            if meeting.transcriptRevisions.count > 1 {
                Picker("Version", selection: $selectedID) {
                    Text("Current").tag(nil as UUID?)
                    ForEach(Array(meeting.transcriptRevisions.dropLast().enumerated()), id: \.element.id) { index, revision in
                        Text("Version \(index + 1) · \(revision.origin == .manual ? "Edited" : revision.origin == .imported ? "Imported" : "Transcribed")").tag(Optional(revision.id))
                    }
                }.disabled(editingRevision != nil || saving)
            }
            Text("Successful retranscription becomes current automatically. Earlier versions remain available.")
                .font(.caption).foregroundStyle(.secondary)
            if let revision = editingRevision ?? selected {
                if let provenance = revision.provenance { Text("\(provenance.provider) · \(provenance.model)").font(.caption).foregroundStyle(.secondary) }
                if revision.sourceAudioRevisionID != meeting.audioRevisionID {
                    Text("This transcript refers to an earlier audio revision.").font(.caption).foregroundStyle(.orange)
                }
                if revision.originalRange != meeting.activeRange {
                    Text("This transcript was generated for a different audio selection. Review or retranscribe it.").font(.caption).foregroundStyle(.orange)
                }
                if let segments = revision.segments, !segments.isEmpty {
                    let resolved = cachedInput == resolutionInput ? cachedSegments : segments
                    ForEach(Array(resolved.enumerated()), id: \.element.id) { index, segment in
                        let display = displayRange(segment)
                        TranscriptEditorRow(segment: segment, source: meeting.audio.first { $0.id == segment.sourceID },
                            text: editingRevision != nil && drafts.indices.contains(index) ? $drafts[index] : .constant(segment.text),
                            editing: editingRevision != nil,
                            seek: seekAction(segment: segment, revision: revision),
                            isCurrent: isCurrent(segment: segment, revision: revision),
                            displayRange: display.range, rangeStatus: display.status).disabled(saving)
                    }
                } else if editingRevision != nil {
                    TextEditor(text: $wholeDraft).frame(minHeight: 100).accessibilityLabel("Transcript text").disabled(saving)
                } else if revision.text.isEmpty {
                    Text("No speech was detected.").foregroundStyle(.secondary)
                } else {
                    Text(revision.text).textSelection(.enabled)
                }
                if editingRevision != nil {
                    HStack {
                        Button("Cancel") { editingRevision = nil; message = nil }.disabled(saving)
                        Button("Save Edit") { save() }.disabled(saving)
                    }
                } else if selectedID == nil {
                    Button("Edit Transcript") {
                        editingRevision = revision; drafts = revision.segments?.map(\.text) ?? []
                        wholeDraft = revision.text; message = nil
                    }
                }
            }
            if let message { Text(message).foregroundStyle(.orange) }
        }
        .onChange(of: resolutionInput, initial: true) { _, input in
            if let revision = input.revision {
                cachedSegments = (revision.segments ?? []).map {
                    TranscriptTimingRecovery.resolved($0, revision: revision, audioRevisionID: input.audioID,
                                                      live: nil, otherRevisions: input.revisions)
                }
            } else { cachedSegments = [] }
            cachedInput = input
        }
    }

    private func displayRange(_ segment: TimedTranscriptSegment) -> (range: AudioRange?, status: String?) {
        guard let range = segment.originalRange else { return (nil, nil) }
        guard let active = meeting.activeRange else { return (range, nil) }
        let start = max(range.start, active.start), end = min(range.end, active.end)
        guard end > start else { return (nil, "Outside active audio") }
        let status = start != range.start || end != range.end ? "Partially outside active audio" : nil
        return (.init(start: start - active.start, end: end - active.start), status)
    }

    private func seekAction(segment: TimedTranscriptSegment, revision: TranscriptRevision) -> (() -> Void)? {
        guard editingRevision == nil, let playback,
              playback.sourceID == nil || playback.sourceID == segment.sourceID,
              let target = playback.seekTarget(for: segment, revision: revision, meeting: meeting) else { return nil }
        return { playback.seek(target) }
    }
    private func isCurrent(segment: TimedTranscriptSegment, revision: TranscriptRevision) -> Bool {
        guard editingRevision == nil, segment.isTimingUncertain != true, let range = segment.originalRange,
              let playback, playback.isPlaying, playback.seekTarget(for: segment, revision: revision, meeting: meeting) != nil,
              let position = playback.originalPosition,
              playback.sourceID == nil || playback.sourceID == segment.sourceID else { return false }
        return range.start <= position && position < range.end
    }

    private func save() {
        guard let base = editingRevision else { return }
        let edit: TranscriptEdit
        if let segments = base.segments, !segments.isEmpty {
            guard drafts.count == segments.count else { message = "The draft could not be saved."; return }
            edit = .segments(zip(segments, drafts).map { .init(segmentID: $0.id, text: $1) })
        } else { edit = .wholeText(wholeDraft) }
        saving = true
        Task {
            switch await saveEdit(base.id, edit) {
            case .saved: editingRevision = nil; message = nil
            case .stale: message = "The current transcript changed while you were editing. Copy your draft, then reopen the editor."
            case .failed: message = "The edit could not be saved. Your draft is still here."
            }
            saving = false
        }
    }
}

struct TranscriptEditorRow: View {
    let segment: TimedTranscriptSegment
    let source: AudioSource?
    @Binding var text: String
    let editing: Bool
    var seek: (() -> Void)? = nil
    var isCurrent = false
    var displayRange: AudioRange? = nil
    var rangeStatus: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                if let source { Text(source.kind == "microphone" ? "Microphone" : source.kind == "application" ? "Meeting audio" : source.kind) }
                if let label = segment.unverifiedSpeakerLabel { Text("\(label) (imported label)") }
                if let range = displayRange ?? (rangeStatus == nil ? segment.originalRange : nil) {
                    if let seek { Button(String(format: "%.1f–%.1f s", range.start, range.end), action: seek).monospacedDigit().help("Seek to this segment") }
                    else { Text(String(format: "%.1f–%.1f s", range.start, range.end)).monospacedDigit() }
                }
                if segment.isTimingUncertain == true { Text("Timing needs review").foregroundStyle(.orange) }
                if let rangeStatus { Text(rangeStatus).foregroundStyle(.orange) }
            }.font(.caption).foregroundStyle(.secondary)
            if editing { TextEditor(text: $text).frame(minHeight: 52).accessibilityLabel("Transcript segment") }
            else if let seek {
                Button(action: seek) { Text(text).fontWeight(isCurrent ? .semibold : .regular).frame(maxWidth: .infinity, alignment: .leading) }
                    .buttonStyle(.plain).help("Seek to this segment")
            } else { Text(text).textSelection(.enabled).fontWeight(isCurrent ? .semibold : .regular) }
        }
    }
}
