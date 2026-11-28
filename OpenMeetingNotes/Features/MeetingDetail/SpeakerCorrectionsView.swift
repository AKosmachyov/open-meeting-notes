import SwiftUI

struct SpeakerCorrectionsView: View {
    let meeting: Meeting
    let revision: DiarizationRevision
    let correct: (UUID, UUID?, SpeakerCorrection) async -> HistoryModel.SpeakerEditResult
    let suggest: (UUID) async -> [SpeakerSuggestion]?
    let enroll: (UUID, UUID) async -> Bool
    let removeProfile: (UUID, UUID) async -> Bool
    @State private var naming: SpeakerLabel?
    @State private var name = ""
    @State private var busy = false
    @State private var message: String?
    @State private var suggestedLabel: SpeakerLabel?
    @State private var suggestions: [SpeakerSuggestion] = []
    @State private var enrollmentLabel: SpeakerLabel?
    @State private var profileRemoval: Participant?

    private var saved: SpeakerCorrectionRevision? { meeting.speakerCorrections?.last { $0.diarizationRevisionID == revision.id } }
    private var snapshot: SpeakerCorrectionRevision { saved ?? SpeakerCorrectionPolicy.initial(revision, transcriptID: meeting.transcriptRevisions.last?.id) }
    private var isCurrent: Bool { revision.sourceAudioRevisionID == meeting.audioRevisionID }
    var body: some View {
        let state = snapshot
        if let saved, saved.transcriptRevisionID != meeting.transcriptRevisions.last?.id || saved.audioSelectionRevisionID != meeting.audioSelection?.id {
            Text("Transcript or audio selection changed since these speaker corrections; review the assignments.").foregroundStyle(.orange)
            Button("Mark Speaker Assignments Reviewed") { apply(.confirmReview) }.disabled(busy || !isCurrent)
        }
        Text("Speaker labels are anonymous until you name them. Labels are local to each source and processing window.")
            .font(.caption).foregroundStyle(.secondary)
        ForEach(state.labels) { label in
            HStack {
                Text("\(sourceName(label.sourceID)) · \(labelName(label, labels: state.labels))")
                if label.confirmedName != nil { Text("Named by you").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("Name") { name = label.confirmedName ?? ""; naming = label }
                    .accessibilityLabel("Name \(labelName(label, labels: state.labels)) in \(sourceName(label.sourceID))")
                    .disabled(busy || !isCurrent)
                if meeting.seriesID != nil, !meeting.participants.isEmpty {
                    Menu("Participant") {
                        ForEach(meeting.participants) { person in
                            Button(person.name) { apply(.confirmParticipant(speakerID: label.id, participantID: person.id)) }
                        }
                    }.accessibilityLabel("Assign participant to \(labelName(label, labels: state.labels)) in \(sourceName(label.sourceID))").disabled(busy || !isCurrent)
                    Button("Suggest") {
                        busy = true
                        Task {
                            if let result = await suggest(label.id) { suggestions = result; suggestedLabel = label }
                            else { message = "Suggestions are unavailable. Install the voice comparison model, review assignments, and use a clear speaker turn of at least two seconds." }
                            busy = false
                        }
                    }.accessibilityLabel("Suggest participant for \(labelName(label, labels: state.labels)) in \(sourceName(label.sourceID))").disabled(busy || !isCurrent)
                    if label.confirmedParticipantID != nil {
                        Button("Save Voice Profile") { enrollmentLabel = label }.accessibilityLabel("Save voice profile for \(labelName(label, labels: state.labels))").disabled(busy || !isCurrent)
                    }
                }
                Menu("Merge into") {
                    ForEach(state.labels.filter { $0.sourceID == label.sourceID && $0.id != label.id }) { target in
                        Button(labelName(target, labels: state.labels)) { apply(.merge(from: label.id, into: target.id)) }
                    }
                }.accessibilityLabel("Merge \(labelName(label, labels: state.labels)) in \(sourceName(label.sourceID)) into another speaker").disabled(busy || !isCurrent || !state.labels.contains(where: { $0.sourceID == label.sourceID && $0.id != label.id }))
            }
        }
        ForEach(revision.turns.sorted { $0.originalRange.start < $1.originalRange.start }) { turn in
            let id = state.assignments.first(where: { $0.turnID == turn.id })?.speakerID
            let label = state.labels.first { $0.id == id }
            let display = displayRange(turn.originalRange)
            HStack {
                Text("\(sourceName(turn.sourceID)) · \(label.map { labelName($0, labels: state.labels) } ?? "Unknown speaker") · \(display)")
                Spacer()
                Menu("Change") {
                    Button("Unknown speaker") { apply(.reassign(turnID: turn.id, speakerID: nil)) }
                    ForEach(state.labels.filter { $0.sourceID == turn.sourceID }) { label in
                        Button(labelName(label, labels: state.labels)) { apply(.reassign(turnID: turn.id, speakerID: label.id)) }
                    }
                    Button("New anonymous speaker") { apply(.addAndReassign(turnID: turn.id, speakerID: UUID())) }
                }.accessibilityLabel("Change speaker for \(sourceName(turn.sourceID)) at \(display)").disabled(busy || !isCurrent)
            }
        }
        if let message { Text(message).foregroundStyle(.orange) }
        if let seriesID = meeting.seriesID, !meeting.participants.isEmpty {
            Menu("Remove Voice Profile") {
                ForEach(meeting.participants) { participant in
                    Button(participant.name, role: .destructive) { profileRemoval = participant }
                }
            }.disabled(busy)
            .confirmationDialog("Remove this voice profile?", isPresented: Binding(get: { profileRemoval != nil }, set: { if !$0 { profileRemoval = nil } }), presenting: profileRemoval) { participant in
                Button("Remove \(participant.name)'s profile", role: .destructive) {
                    profileRemoval = nil; busy = true
                    Task { message = await removeProfile(seriesID, participant.id) ? "Voice profile removed." : "The voice profile could not be removed."; busy = false }
                }
                Button("Cancel", role: .cancel) { profileRemoval = nil }
            } message: { _ in Text("This removes local voice comparison data, not recordings or speaker names.") }
        }
        Color.clear.frame(height: 0).sheet(item: $suggestedLabel) { label in
            VStack(alignment: .leading, spacing: 12) {
                Text("Possible matches").font(.headline)
                Text("Suggestions can be wrong. Confirm a participant only if you recognize the speaker; otherwise leave the label anonymous.").foregroundStyle(.secondary)
                if suggestions.isEmpty { Text("No saved voice profiles are available for comparison.") }
                ForEach(suggestions) { item in
                    if let participant = meeting.participants.first(where: { $0.id == item.participantID }) {
                        Button("Confirm \(participant.name)") { suggestedLabel = nil; apply(.confirmParticipant(speakerID: label.id, participantID: participant.id)) }
                    }
                }
                Button("Keep Anonymous") { suggestedLabel = nil }
            }.padding().frame(width: 420)
        }
        .confirmationDialog("Save a local voice profile?", isPresented: Binding(get: { enrollmentLabel != nil }, set: { if !$0 { enrollmentLabel = nil } }), presenting: enrollmentLabel) { label in
            Button("Save Voice Profile") {
                enrollmentLabel = nil
                guard let participantID = label.confirmedParticipantID else { return }
                busy = true
                Task { message = await enroll(label.id, participantID) ? "Voice profile saved on this Mac." : "The profile could not be saved. Install the comparison model and use a clear speaker turn of at least two seconds."; busy = false }
            }
            Button("Cancel", role: .cancel) { enrollmentLabel = nil }
        } message: { _ in Text("A short clear segment is converted into a voice comparison profile stored on this Mac. You can remove it at any time.") }
        Color.clear.frame(height: 0).sheet(item: $naming) { label in
            VStack(alignment: .leading, spacing: 16) {
                Text("Name speaker").font(.headline)
                Text("This name is assigned by you to this local speaker label.").foregroundStyle(.secondary)
                TextField("Name", text: $name)
                HStack {
                    Button("Cancel") { naming = nil }
                    Button("Clear Name") { naming = nil; apply(.name(speakerID: label.id, name: nil)) }
                    Spacer()
                    Button("Save") { let value = name; naming = nil; apply(.name(speakerID: label.id, name: value)) }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding().frame(width: 360)
        }
    }
    private func apply(_ correction: SpeakerCorrection) {
        guard !busy else { return }
        busy = true
        let expected = saved?.id
        Task {
            switch await correct(revision.id, expected, correction) {
            case .saved: message = nil
            case .stale: message = "Speaker assignments changed. Review the latest version and try again."
            case .failed: message = "The correction could not be saved. Previous results are unchanged."
            }
            busy = false
        }
    }
    private func labelName(_ label: SpeakerLabel, labels: [SpeakerLabel]) -> String {
        if let name = label.confirmedName { return name }
        let related = labels.filter { $0.sourceID == label.sourceID }
        return "Speaker \((related.firstIndex(where: { $0.id == label.id }) ?? 0) + 1)"
    }
    private func sourceName(_ id: UUID) -> String {
        switch meeting.audio.first(where: { $0.id == id })?.kind {
        case "microphone": "Microphone"
        case "application": "Meeting audio"
        default: "Audio source"
        }
    }
    private func time(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let seconds = Int(min(max(0, value), 3_153_600_000))
        return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }
    private func displayRange(_ range: AudioRange) -> String {
        guard let active = meeting.activeRange else { return "\(time(range.start))–\(time(range.end))" }
        let start = max(range.start, active.start), end = min(range.end, active.end)
        guard end > start else { return "Outside active audio" }
        let suffix = start != range.start || end != range.end ? " (partially outside active audio)" : ""
        return "\(time(start - active.start))–\(time(end - active.start))\(suffix)"
    }
}
