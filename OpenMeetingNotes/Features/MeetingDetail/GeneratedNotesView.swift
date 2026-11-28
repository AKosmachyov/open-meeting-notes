import AppKit
import SwiftUI

struct GeneratedNotesView: View {
    let meeting: Meeting
    let scale: CGFloat
    let prepare: () async throws -> NoteGenerationOptions
    let start: (PreparedNoteGeneration) async -> Bool
    let cancel: (UUID) async -> Bool
    let edit: (UUID, NoteEdit) async -> UUID?
    let openTranscriptionSettings: () -> Void

    @State private var generationOptions: NoteGenerationOptions?
    @State private var busy = false
    @State private var message: String?
    @State private var pending: PendingEdit?
    @State private var debounce: Task<Void, Never>?
    @State private var saving = false
    @State private var saveFailed = false
    @State private var copied = false
    @State private var copyFeedback: Task<Void, Never>?
    @FocusState private var focusedField: PartialKeyPath<NoteDraft>?

    private struct PendingEdit {
        var revisionID: UUID
        var saved: NoteDraft
        var draft: NoteDraft
    }

    private var selected: GeneratedNoteRevision? {
        meeting.generatedNoteRevisions?.last
    }

    private var activeJob: NoteGenerationJob? {
        guard let job = meeting.noteGenerationJobs?.last,
              job.state == .queued || job.state == .running else { return nil }
        return job
    }

    private var currentTranscript: TranscriptRevision? {
        NoteValidation.currentTranscript(meeting: meeting)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5 * scale) {
            toolbar
            if let job = activeJob {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Generating with \(job.providerName) · \(job.model)")
                    Text(job.costEstimate.map { "Estimated cost \($0.formattedUSD)" } ?? "Cost estimate unavailable")
                }
                .font(.system(size: 12 * scale))
                .foregroundStyle(NotebookStyle.ink.opacity(0.75))
            }
            if saveFailed { saveError }
            ScrollView {
                VStack(alignment: .leading, spacing: 7 * scale) {
                    if let revision = selected { metadata(revision) }
                    if currentTranscript == nil, activeJob == nil {
                        Text(meeting.transcriptRevisions.isEmpty
                             ? "Transcribe this recording to generate notes."
                             : "Save a transcript with text to generate notes.")
                            .font(.callout).foregroundStyle(NotebookStyle.leather)
                    } else if let message {
                        Text(message).font(.callout).foregroundStyle(NotebookStyle.leather)
                    } else if meeting.noteGenerationJobs?.last?.state == .failed {
                        Text(selected == nil ? "Generation failed." : "Generation failed. Your current notes are still available.")
                            .font(.callout).foregroundStyle(NotebookStyle.leather)
                    }
                    Rectangle().fill(NotebookStyle.edge.opacity(0.4)).frame(height: 1)
                    if let revision = selected {
                        document(revision)
                    } else if currentTranscript != nil {
                        Text("Generate notes from the transcript.")
                            .font(.callout)
                            .foregroundStyle(NotebookStyle.ink.opacity(0.75))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 12 * scale)
            }
        }
        .padding(.horizontal, 24 * scale)
        .padding(.top, 10 * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(NotebookStyle.ink)
        .onDisappear {
            if !saveFailed { savePending() }
            copyFeedback?.cancel()
        }
        .onChange(of: currentTranscript?.id) { message = nil }
        .sheet(item: $generationOptions) { options in
            NoteGenerationConfirmationView(
                options: options,
                hasPreviousNotes: meeting.generatedNoteRevisions?.isEmpty == false
            ) { request in
                performGeneration("Generation could not start. The transcript or provider may have changed.") {
                    await start(request)
                }
            }
        }
    }

    private var saveError: some View {
        HStack {
            Text("Changes couldn’t be saved. Check for empty paragraphs or action details that differ from the transcript.")
                .foregroundStyle(NotebookStyle.leather)
            Button("Retry", action: savePending)
            Button("Discard Changes") {
                focusedField = nil
                pending = nil
                saveFailed = false
            }
        }.font(.callout)
    }

    private var toolbar: some View {
        HStack(spacing: 12 * scale) {
            Text("AI Notes")
                .font(.system(size: 18 * scale, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Rectangle().fill(NotebookStyle.edge.opacity(0.65))
                .frame(width: 1, height: 16 * scale)
                .accessibilityHidden(true)
            generationControl
            Spacer(minLength: 0)
            if let revision = selected {
                Button {
                    copy(displayedDraft(revision))
                } label: {
                    Label(copied ? "Copied" : "Copy Notes", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .padding(.horizontal, 10 * scale)
                        .padding(.vertical, 5 * scale)
                        .background(NotebookStyle.paper.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(NotebookStyle.edge.opacity(0.65)))
                }
                .buttonStyle(NotebookTextButtonStyle())
                .accessibilityIdentifier("copy-ai-notes")
            }
        }.font(.system(size: 14 * scale))
    }

    @ViewBuilder private var generationControl: some View {
        if let job = activeJob {
            ProgressView().controlSize(.small)
            Button("Cancel Generation") {
                performGeneration("Generation could not be cancelled.") { await cancel(job.id) }
            }
            .buttonStyle(NotebookTextButtonStyle())
            .disabled(busy)
        } else if currentTranscript == nil {
            Button("Transcription Settings…", action: openTranscriptionSettings)
                .buttonStyle(MeetingSettingsSecondaryStyle(fontSize: 13 * scale, height: 27 * scale))
        } else {
            Button(selected == nil ? "Generate Notes…" : "Generate New Notes…") {
                prepareGeneration()
            }
            .buttonStyle(MeetingSettingsSecondaryStyle(fontSize: 13 * scale, height: 27 * scale))
            .disabled(busy || pending != nil)
        }
    }

    private func prepareGeneration() {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                generationOptions = try await prepare()
            } catch NoteGenerationError.noUsableProvider {
                message = "Add or update a provider in App Settings → Providers."
            } catch NoteGenerationError.transcriptNeedsUpdate {
                message = "The transcript changed. Reopen this recording to refresh it."
            } catch NoteGenerationError.invalidInput {
                message = "The saved transcript has inconsistent segment data. Rerun transcription in Meeting Settings."
            } catch NoteGenerationError.contextTooLarge {
                message = "This transcript is too large for one notes request. Trim the recording to a shorter selection and transcribe it."
            } catch {
                message = "Notes setup could not be loaded. Try again."
            }
        }
    }

    private func performGeneration(_ error: String, operation: @escaping () async -> Bool) {
        busy = true
        message = nil
        Task {
            if !(await operation()) { message = error }
            busy = false
        }
    }

    private func metadata(_ revision: GeneratedNoteRevision) -> some View {
        HStack(spacing: 10 * scale) {
            if let template = revision.template {
                Label(template.name, systemImage: template.symbol)
            }
            if let cost = revision.draft.formattedReportedCost {
                Text("Reported cost \(cost)").help("Cost reported by the provider in USD.")
            } else if let estimate = meeting.noteGenerationJobs?.last(where: { $0.id == revision.jobID })?.costEstimate {
                Text("Estimated cost \(estimate.formattedUSD)")
                    .help("Preflight estimate in USD. The provider did not report a billed amount.")
            }
            if isStale(revision) {
                Text("Transcript or speakers changed since these notes were generated.")
                    .italic()
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if !isStale(revision), !saveFailed {
                Text(pending == nil ? "Saved" : "Saving…")
                    .accessibilityIdentifier("ai-notes-save-status")
                    .fixedSize()
            }
        }
        .font(.system(size: 12 * scale))
        .foregroundStyle(NotebookStyle.ink.opacity(0.73))
    }

    private func document(_ revision: GeneratedNoteRevision) -> some View {
        let draft = displayedDraft(revision)
        let editable = !isStale(revision)
        return VStack(alignment: .leading, spacing: 9 * scale) {
            if editable {
                Text("Click any paragraph to edit")
                    .font(.system(size: 13 * scale)).italic()
                    .foregroundStyle(NotebookStyle.ink.opacity(0.72))
            }
            VStack(alignment: .leading, spacing: 20 * scale) {
                paragraphs("Summary", items: \.summary, draft: draft, revision: revision, editable: editable)
                paragraphs("Decisions", items: \.decisions, draft: draft, revision: revision, editable: editable)
                if !draft.actions.isEmpty {
                    VStack(alignment: .leading, spacing: 8 * scale) {
                        heading("Action Items")
                        ForEach(draft.actions.indices, id: \.self) { index in
                            actionRow(index, draft: draft, revision: revision, editable: editable)
                        }
                    }
                }
            }.padding(.horizontal, 14 * scale)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func paragraphs(
        _ title: String,
        items: WritableKeyPath<NoteDraft, [NoteDraftItem]>,
        draft: NoteDraft,
        revision: GeneratedNoteRevision,
        editable: Bool
    ) -> some View {
        if !draft[keyPath: items].isEmpty {
            VStack(alignment: .leading, spacing: 5 * scale) {
                heading(title)
                ForEach(draft[keyPath: items].indices, id: \.self) { index in
                    let field = items.appending(path: \.[index].text)
                    paragraph("\(title) paragraph \(index + 1)", field: field, revision: revision, editable: editable)
                }
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 23 * scale, weight: .bold, design: .serif))
            .accessibilityAddTraits(.isHeader)
    }

    private func actionRow(
        _ index: Int, draft: NoteDraft, revision: GeneratedNoteRevision, editable: Bool
    ) -> some View {
        let action = draft.actions[index]
        let field = \NoteDraft.actions[index].isCompleted
        return HStack(alignment: .top, spacing: 10 * scale) {
            Toggle(isOn: Binding(
                get: { displayedDraft(revision)[keyPath: field] == true },
                set: { update(revision, field: field, value: $0) }
            )) {
                Text("Complete action \(index + 1): \(action.text)")
            }
            .labelsHidden()
            .toggleStyle(.checkbox)
            .disabled(!editable)
            .padding(.top, 4 * scale)
            VStack(alignment: .leading, spacing: 3 * scale) {
                paragraph("Action \(index + 1)", field: \NoteDraft.actions[index].text,
                          revision: revision, editable: editable)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12 * scale) { actionDetails(index, revision: revision, editable: editable) }
                    VStack(alignment: .leading, spacing: 4 * scale) {
                        actionDetails(index, revision: revision, editable: editable)
                    }
                }
                .font(.system(size: 13 * scale))
                .foregroundStyle(NotebookStyle.ink.opacity(0.76))
            }
        }
    }

    private func actionDetails(_ index: Int, revision: GeneratedNoteRevision, editable: Bool) -> some View {
        Group {
            actionDetail("Owner", field: \NoteDraft.actions[index].owner, revision: revision, editable: editable)
            actionDetail("Due", field: \NoteDraft.actions[index].dueDate, revision: revision, editable: editable)
        }
    }

    private func actionDetail(
        _ label: String, field: WritableKeyPath<NoteDraft, String?>,
        revision: GeneratedNoteRevision, editable: Bool
    ) -> some View {
        HStack(spacing: 3) {
            Text("\(label):")
            if editable {
                TextField(label, text: Binding(
                    get: { displayedDraft(revision)[keyPath: field] ?? "" },
                    set: { value in
                        update(revision, field: field, value: value.isEmpty ? nil : value)
                    }
                ), prompt: Text("Not specified").foregroundStyle(NotebookStyle.ink.opacity(0.68)))
                .textFieldStyle(.plain)
                .focused($focusedField, equals: field)
                .fixedSize(horizontal: true, vertical: false)
                .help("Use wording from the original transcript excerpt.")
            } else {
                Text(displayedDraft(revision)[keyPath: field] ?? "Not specified")
                    .textSelection(.enabled)
            }
        }
    }

    private func paragraph(
        _ label: String, field: WritableKeyPath<NoteDraft, String>,
        revision: GeneratedNoteRevision, editable: Bool
    ) -> some View {
        Group {
            if editable {
                TextField(label, text: Binding(
                    get: { displayedDraft(revision)[keyPath: field] },
                    set: { update(revision, field: field, value: $0) }
                ), axis: .vertical)
                .textFieldStyle(.plain)
                .focused($focusedField, equals: field)
                .tint(NotebookStyle.ink)
            } else {
                Text(displayedDraft(revision)[keyPath: field]).textSelection(.enabled)
            }
        }
        .font(.system(size: 16 * scale))
        .lineSpacing(3 * scale)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 5 * scale)
        .background {
            if focusedField == field {
                RoundedRectangle(cornerRadius: 9).fill(NotebookStyle.highlight.opacity(0.48))
                    .padding(.horizontal, -9 * scale)
            }
        }
    }

    private func displayedDraft(_ revision: GeneratedNoteRevision) -> NoteDraft {
        pending?.draft ?? revision.draft
    }

    private func update<Value>(
        _ revision: GeneratedNoteRevision, field: WritableKeyPath<NoteDraft, Value>, value: Value
    ) {
        var next = pending ?? .init(revisionID: revision.id, saved: revision.draft, draft: revision.draft)
        next.draft[keyPath: field] = value
        pending = next
        saveFailed = false
        debounce?.cancel()
        debounce = Task {
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            savePending()
        }
    }

    private func savePending() {
        debounce?.cancel()
        debounce = nil
        guard !saving, pending != nil else { return }
        saving = true
        saveFailed = false
        Task {
            defer { saving = false }
            // Continue from the revision just committed if typing continued during the write.
            while let snapshot = pending, snapshot.draft != snapshot.saved {
                guard let nextID = await edit(snapshot.revisionID, .replaceDraft(snapshot.draft)) else {
                    if pending?.draft != snapshot.draft { continue }
                    saveFailed = true
                    return
                }
                pending?.revisionID = nextID
                pending?.saved = snapshot.draft
            }
            pending = nil
        }
    }

    private func copy(_ draft: NoteDraft) {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(draft.clipboardText, forType: .string)
        copyFeedback?.cancel()
        copyFeedback = Task {
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = false
        }
    }

    private func isStale(_ revision: GeneratedNoteRevision) -> Bool {
        revision.transcriptRevisionID != currentTranscript?.id
            || revision.speakerStateID != NoteValidation.speakerStateID(meeting: meeting)
    }
}
