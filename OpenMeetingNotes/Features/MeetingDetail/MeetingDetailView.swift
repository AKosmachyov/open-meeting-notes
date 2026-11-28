import AppKit
import SwiftUI

struct MeetingDetailView: View {
    private struct PlaybackInput: Equatable {
        let selectionID: UUID?
        let audio: [AudioSource]
        let recordingState: PersistedRecordingState?
    }
    private struct TranscriptResolutionInput: Equatable, Sendable {
        let revision: TranscriptRevision?
        let revisions: [TranscriptRevision]
        let audioID: UUID?
        let live: LiveTranscriptRecord?
        let diarization: DiarizationRevision?
        let corrections: [SpeakerCorrectionRevision]?
        let audio: [AudioSource]
        let meeting: Meeting
    }
    let meeting: Meeting
    var savedPeople: SavedPeopleActions? = nil
    var pageInsetScale: CGFloat = 1
    // Keep the compact window's typography and control sizes at every width.
    private let visualScale: CGFloat = 0.85
    var liveStatus: LiveSessionStatus? = nil
    var startingProcessing = false
    var automaticProcessingResult: AutomaticRecordingProcessingResult? = nil
    @State var playback: PlaybackModel? = nil
    @State var languages: MeetingLanguageModel? = nil
    var loadLive: (() async throws -> LiveTranscriptRecord?)? = nil
    var fileOptions: () async throws -> [LiveModelOption] = { [] }
    var startTranscription: (String?) async -> HistoryModel.RetryResult = { _ in
        .unavailable
    }
    var installSpeech: () async -> Bool = { false }
    var editTranscript:
        (UUID, TranscriptEdit) async -> HistoryModel.TranscriptEditResult = {
            _,
            _ in .failed
        }
    var saveTitle: (String) async -> Bool = { _ in false }
    var cancelTranscription: (UUID) async -> Bool = { _ in false }
    var startSpeakers: () async -> HistoryModel.RetryResult = { .unavailable }
    var cancelSpeakers: (UUID) async -> Bool = { _ in false }
    var correctSpeakers:
        (UUID, UUID?, SpeakerCorrection) async -> HistoryModel.SpeakerEditResult =
            { _, _, _ in .failed }
    var suggestSpeaker: (UUID) async -> [SpeakerSuggestion]? = { _ in nil }
    var enrollSpeaker: (UUID, UUID) async -> Bool = { _, _ in false }
    var removeSpeakerProfile: (UUID, UUID) async -> Bool = { _, _ in false }
    var setAudioSelection: (UUID?, UUID, AudioRange?) async -> Bool = {
        _,
        _,
        _ in false
    }
    var importTranscript: (URL) async -> Bool = { _ in false }
    var exportAudio: (Bool, UUID?, URL) async -> String? = { _, _, _ in
        "Audio export is unavailable."
    }
    var exportTranscript: (Bool, URL) async -> String? = { _, _ in
        "Transcript export is unavailable."
    }
    var prepareNotes: () async throws -> NoteGenerationOptions = { throw NoteGenerationError.unavailable }
    var startNotes: (PreparedNoteGeneration) async -> Bool = { _ in false }
    var cancelNotes: (UUID) async -> Bool = { _ in false }
    var editNote: (UUID, NoteEdit) async -> UUID? = { _, _ in nil }
    var remoteProviders: () async -> [ProviderConfiguration] = { [] }
    var prepareRemote: (UUID) async -> PreparedRemoteTranscription? = { _ in nil
    }
    var startRemote: (PreparedRemoteTranscription) async -> Bool = { _ in false
    }
    var chooseExportDestination: (String, String) async -> ExportDestination? =
        { _, _ in nil }
    var resumeTranscription: (UUID, String?) async -> HistoryModel.RetryResult =
        { _, _ in .unavailable }
    @State private var models: [LiveModelOption] = []
    @State private var selectedModel: String? = nil
    @State private var processingMessage: String?
    @State private var processingAction = false
    @State private var missingAppleSpeech = false
    @State private var speakerAction = false
    @State private var speakerMessage: String?
    @State private var liveTranscript: LiveTranscriptRecord?
    @State private var liveLoadFailed = false
    @State private var showingLiveTranscript = false
    private struct LiveTranscriptInput: Equatable {
        let meetingID: UUID
        let audioRevisionID: UUID?
        let sourceIDs: Set<UUID>
        let recordingState: PersistedRecordingState?
    }

    private var liveTranscriptInput: LiveTranscriptInput {
        .init(meetingID: meeting.id, audioRevisionID: meeting.audioRevisionID,
              sourceIDs: Set(meeting.audio.map(\.id)), recordingState: meeting.recordingSession?.state)
    }
    private var effectiveLiveStatus: LiveSessionStatus? {
        #if DEBUG
            if let preview = DesignPreviewFixture.liveWarningStatus(
                for: meeting
            ) {
                return preview
            }
        #endif
        return liveStatus
    }
    @State private var liveNotice = LiveTranscriptionNotice()
    private struct LiveNoticeInput: Hashable {
        let meetingID: UUID
        let sources: Set<UUID>
    }
    private var liveNoticeInput: LiveNoticeInput {
        .init(
            meetingID: meeting.id,
            sources: Set(
                meeting.audio.compactMap { source in
                    guard
                        let state = effectiveLiveStatus?.tracks[source.id]?
                            .state, state == .failed || state == .unavailable
                    else { return nil }
                    return source.id
                }
            )
        )
    }
    private var liveNoticeSourceNames: String {
        meeting.audio.filter { liveNotice.visibleSources.contains($0.id) }
            .map { $0.kind == "microphone" ? "Microphone" : "Meeting audio" }
            .joined(separator: " and ")
    }
    @State private var exporting = false
    @State private var exportOriginal = false
    @State private var exportSourceID: UUID?
    @State private var exportMessage: String?
    @State private var exportTask: Task<Void, Never>?
    var revealFiles: () -> Void = {}
    @State private var selectedTab = 0
    @State private var cachedResolutionInput: TranscriptResolutionInput?
    @State private var cachedResolvedSegments: [TimedTranscriptSegment] = []
    @State private var cachedDuplicateSegments: Set<UUID> = []
    @State private var cachedPassages: [TranscriptPassages.Passage] = []
    @State private var cachedSpeakerIndex: TranscriptSpeakerIndex?
    private typealias SpeakerRow = TranscriptSpeakerIndex.SpeakerRow
    @State private var cachedSpeakerRows: [SpeakerRow] = []
    @State private var people: [SavedPerson] = []
    @State private var selectedPersonID: UUID?
    @State private var createSeparatePerson = false
    @State private var showingSavedPeople = false
    @State private var showingTools = false
    @State private var editing = false
    @State private var editBase: TranscriptRevision?
    @State private var titleDraft = ""
    @State private var textDrafts: [String] = []
    @State private var speakerDrafts: [String] = []
    @AppStorage("rememberedSpeakerNames") private var rememberedSpeakerData =
        Data()
    @State private var renamingSpeaker: SpeakerRow.ID?
    @State private var speakerNameDraft = ""
    @FocusState private var speakerNameFocused: Bool
    @State private var highlightedSpeakerSuggestion: String?
    @State private var speakerRenameBusy = false
    @State private var speakerRenameMessage: String?
    @State private var wholeDraft = ""
    @State private var editSaving = false
    @State private var editMessage: String?
    @State private var showingPlaybackSettings = false
    @State private var showingTrim = false
    @State private var trimming = false
    @State private var trimStart = 0.0
    @State private var trimEnd = 0.0
    @State private var trimBusy = false
    @State private var draggingTrimStart: Bool?
    @State private var trimError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    if editing {
                        TextField("Meeting title", text: $titleDraft)
                            .font(
                                .system(
                                    size: 29 * visualScale,
                                    weight: .bold,
                                    design: .serif
                                )
                            )
                            .notebookInput().disabled(editSaving)
                    } else {
                        Text(meeting.title).font(
                            .system(
                                size: 29 * visualScale,
                                weight: .bold,
                                design: .serif
                            )
                        )
                        .lineLimit(2).help(meeting.title)
                    }
                    Spacer(minLength: 0)
                    meetingActions
                }
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                    Text(
                        meeting.createdAt,
                        format: .dateTime.month(.abbreviated).day().year()
                            .hour().minute()
                    )
                    if let duration = meeting.recordingSession?.activeDuration {
                        Text("·  \(Self.time(duration))")
                    }
                }.font(.system(size: 12 * visualScale)).foregroundStyle(
                    NotebookStyle.ink.opacity(0.8)
                )
                .lineLimit(1).minimumScaleFactor(0.8)

                processingStatus
            }.padding(.bottom, 12)
            if let editMessage {
                Text(editMessage).font(.caption).foregroundStyle(.orange)
                    .padding(.bottom, 8)
            }
            if exporting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Exporting…")
                    Button("Cancel") { exportTask?.cancel() }
                }.font(.caption).padding(.bottom, 8)
            }
            if let exportMessage {
                Text(exportMessage).font(.caption).foregroundStyle(.orange)
                    .padding(.bottom, 8)
            }
            HStack(spacing: 0) {
                tabButton("Transcript", icon: "quote.opening", index: 0)
                tabButton("Notes", icon: "doc.text", index: 1)
                tabButton("Speakers", icon: "person.2", index: 2)
                Spacer()
            }
            Rectangle().fill(NotebookStyle.edge.opacity(0.65)).frame(height: 1)
            if selectedTab == 0 {
                transcriptPage
            } else if selectedTab == 2 {
                speakersPage
            } else {
                GeneratedNotesView(
                    meeting: meeting,
                    scale: visualScale,
                    prepare: prepareNotes,
                    start: startNotes,
                    cancel: cancelNotes,
                    edit: editNote,
                    openTranscriptionSettings: { showingTools = true }
                )
            }
            VStack(alignment: .leading, spacing: 10) {
                Rectangle().fill(NotebookStyle.edge.opacity(0.55)).frame(
                    height: 1
                )
                if trimming {
                    HStack {
                        Label("Trim recording", systemImage: "scissors")
                            .fontWeight(.semibold)
                        Spacer()
                        Text("\(Self.time(trimStart)) – \(Self.time(trimEnd))")
                            .monospacedDigit()
                    }.font(.caption)
                    Text("Drag the handles to choose the audio to keep.").font(
                        .caption
                    ).foregroundStyle(.secondary)
                }
                playbackBar
            }.padding(.top, 12)
        }
        .padding(.leading, 24 * pageInsetScale)
        .padding(.trailing, 40 * pageInsetScale)
        .padding(.top, 24 * pageInsetScale)
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .topLeading
        )
        .sheet(isPresented: $showingTools) {
            meetingSettings
                .frame(width: 760, height: 780)
                .presentationBackground(.clear)
        }
        .sheet(isPresented: $showingTrim) {
            VStack(alignment: .trailing) {
                Button("Done") { showingTrim = false }.padding([
                    .top, .trailing,
                ])
                Form {
                    AudioTrimView(meeting: meeting, apply: setAudioSelection)
                }.formStyle(.grouped)
            }.frame(minWidth: 650, minHeight: 400)
        }
        .task(
            id: PlaybackInput(
                selectionID: meeting.audioSelection?.id,
                audio: meeting.audio,
                recordingState: meeting.recordingSession?.state
            )
        ) {
            guard let playback, meeting.recordingSession?.state != .recording
            else { return }
            if !meeting.audio.flatMap(\.chunks).isEmpty {
                await playback.select(sourceID: nil, meeting: meeting)
            }
        }
        .task(id: liveTranscriptInput) {
            let interval: Duration = meeting.recordingSession?.state == .recording ? .milliseconds(500) : .seconds(2)
            while !Task.isCancelled {
                do {
                    let record = try await loadLive?()
                    guard !Task.isCancelled else { return }
                    liveTranscript = record
                    liveLoadFailed = false
                } catch {
                    guard !Task.isCancelled else { return }
                    liveLoadFailed = true
                }
                do { try await Task.sleep(for: interval) } catch { break }
            }
        }
        .task(id: transcriptResolutionInput) {
            let input = transcriptResolutionInput
            let preparation = Task.detached(priority: .userInitiated) {
                let speakers = TranscriptSpeakerIndex(meeting: input.meeting)
                guard let revision = input.revision else {
                    return (
                        speakers, [TimedTranscriptSegment](), Set<UUID>(),
                        [TranscriptPassages.Passage](),
                        [TranscriptSpeakerIndex.SpeakerRow]()
                    )
                }
                let segments = (revision.segments ?? []).map {
                    TranscriptTimingRecovery.resolved(
                        $0,
                        revision: revision,
                        audioRevisionID: input.audioID,
                        live: input.live,
                        otherRevisions: input.revisions
                    )
                }
                let duplicates = TranscriptCrossSourceDuplicates.hiddenIDs(
                    segments,
                    preferredSourceIDs: Set(
                        input.audio.filter { $0.kind == "application" }.map(
                            \.id
                        )
                    )
                )
                let labels = segments.map { speakers.label(for: $0) }
                let visible = segments.enumerated().compactMap {
                    index,
                    segment -> TranscriptPassages.Item? in
                    guard !duplicates.contains(segment.id) else { return nil }
                    return .init(
                        index: index,
                        segment: segment,
                        speaker: labels[index]
                    )
                }
                return (
                    speakers, segments, duplicates,
                    TranscriptPassages.group(visible),
                    speakers.speakerRows(in: segments, hiddenIDs: duplicates)
                )
            }
            let result = await withTaskCancellationHandler {
                await preparation.value
            } onCancel: {
                preparation.cancel()
            }
            guard !Task.isCancelled else { return }
            cachedSpeakerIndex = result.0
            cachedResolvedSegments = result.1
            cachedDuplicateSegments = result.2
            cachedPassages = result.3
            cachedSpeakerRows = result.4
            cachedResolutionInput = input
        }
        .onChange(of: meeting.id) { _, _ in
            renamingSpeaker = nil
            speakerRenameMessage = nil
        }
        .task(id: liveNoticeInput) {
            let input = liveNoticeInput
            liveNotice.update(
                meetingID: input.meetingID,
                failedSources: input.sources,
                now: .now
            )
            while let deadline = liveNotice.nextDeadline {
                do {
                    try await Task.sleep(
                        for: .seconds(max(0, deadline.timeIntervalSinceNow))
                    )
                } catch { return }
                guard !Task.isCancelled, liveNotice.meetingID == input.meetingID
                else { return }
                liveNotice.expire(now: .now)
            }
        }
        .onDisappear { playback?.stop() }
    }

    private var meetingActions: some View {
        HStack(spacing: 8) {
            if editing {
                Button("Cancel") {
                    editing = false
                    editMessage = nil
                }.buttonStyle(NotebookButtonStyle()).disabled(editSaving)
                Button("Save") { saveInlineEdit() }
                    .buttonStyle(
                        MeetingSettingsDoneStyle(
                            fontSize: 12 * visualScale,
                            horizontalPadding: 18
                        )
                    )
                    .disabled(
                        editSaving
                            || titleDraft.trimmingCharacters(
                                in: .whitespacesAndNewlines
                            ).isEmpty
                    )
            } else {
                Button {
                    showingTools = true
                } label: {
                    Image(systemName: "gearshape").font(
                        .system(size: 18 * visualScale)
                    )
                    .frame(width: 34, height: 34)
                }
                .buttonStyle(NotebookTextButtonStyle())
                .fixedSize()
                .help(
                    "Meeting Settings — choose models and reprocess this meeting"
                )
                .accessibilityLabel("Meeting Settings")
                Button {
                    beginInlineEdit()
                } label: {
                    Image(systemName: "pencil").font(
                        .system(size: 18 * visualScale)
                    )
                    .frame(width: 34, height: 34)
                }
                .buttonStyle(NotebookTextButtonStyle())
                .help("Edit meeting")
                .accessibilityLabel("Edit meeting")
            }
            Menu {
                Button {
                    chooseExport(ext: "txt", audio: false, timed: false)
                } label: {
                    Label("Export Text…", systemImage: "doc.text")
                }
                .disabled(meeting.transcriptRevisions.isEmpty || exporting)
                Button {
                    chooseExport(ext: "wav", audio: true, timed: false)
                } label: {
                    Label("Export Audio…", systemImage: "waveform")
                }
                .disabled(
                    meeting.audio.flatMap(\.chunks).isEmpty || exporting
                        || meeting.recordingSession?.state == .recording
                        || meeting.recordingSession?.state == .paused
                )
                Divider()
                Button(action: revealFiles) {
                    Label("Show in Finder", systemImage: "folder")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 18 * visualScale))
                    .frame(width: 24 * visualScale, height: 36)
            }
            .accessibilityLabel("Meeting actions").help("Meeting actions")
            .menuStyle(.borderlessButton).fixedSize()
        }.font(.system(size: 12 * visualScale)).fixedSize()
    }

    private var displayedTranscript: TranscriptRevision? {
        if editing, let editBase { return editBase }
        return meeting.transcriptRevisions.last
    }

    private struct ProcessingStatusItem: Identifiable {
        enum Kind: Hashable { case transcription, speakers }
        let id: Kind
        let text: String
        let active: Bool
        let retry: Bool
    }

    private var processingStatuses: [ProcessingStatusItem] {
        [
            processingStatusItem(
                kind: .transcription,
                title: "Transcription",
                state: meeting.jobs.last?.state,
                starting: startingProcessing || processingAction,
                failedToStart: automaticProcessingResult?.transcriptionStarted
                    == false,
                ready: meeting.transcriptRevisions.isEmpty ? nil
                    : NoteValidation.currentTranscript(meeting: meeting) != nil
                        ? "Transcript ready" : "Transcript needs updating",
                progress: meeting.jobs.last?.progress
            ),
            processingStatusItem(
                kind: .speakers,
                title: "Speaker detection",
                state: meeting.diarizationJobs?.last?.state,
                starting: startingProcessing || speakerAction,
                failedToStart: automaticProcessingResult?.speakersStarted
                    == false,
                ready: meeting.diarizationRevisions?.isEmpty == false
                    ? "Speakers detected" : nil
            ),
        ]
        .compactMap { $0 }
    }

    private func processingStatusItem(
        kind: ProcessingStatusItem.Kind,
        title: String,
        state: ProcessingState?,
        starting: Bool,
        failedToStart: Bool,
        ready: String?,
        progress: Double? = nil
    ) -> ProcessingStatusItem? {
        let active = state == .queued || state == .running || starting
        let failed =
            state == .failed
            || (failedToStart && (state == nil || state == .cancelled))
        let text: String
        if active {
            let percent =
                progress.flatMap {
                    $0.isFinite ? " \(Int(min(max($0, 0), 1) * 100))%" : nil
                } ?? ""
            text =
                "\(title) \(state == .queued ? "queued" : "in progress…")\(percent)"
        } else if failed {
            text = "\(title) failed"
        } else if state == .cancelled {
            text = "\(title) cancelled"
        } else if let ready {
            text = ready
        } else if state == .completed {
            text = "\(title) complete"
        } else {
            return nil
        }
        return ProcessingStatusItem(
            id: kind,
            text: text,
            active: active,
            retry: !active && (failed || state == .cancelled)
        )
    }

    @ViewBuilder private var processingStatus: some View {
        if meeting.recordingSession?.state != .recording
            && meeting.recordingSession?.state != .paused
        {
            let statuses = processingStatuses
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) {
                        ForEach(statuses) { status in
                            if status.id != statuses.first?.id {
                                Text("·").accessibilityHidden(true)
                            }
                            processingStatusControl(status)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(statuses) { status in
                            processingStatusControl(status)
                        }
                    }
                }
                if let speakerMessage {
                    Text(speakerMessage).fixedSize(
                        horizontal: false,
                        vertical: true
                    )
                }
            }.font(.caption).foregroundStyle(NotebookStyle.ink)
        }
    }

    private func processingStatusControl(_ status: ProcessingStatusItem)
        -> some View
    {
        HStack(spacing: 6) {
            if status.active { ProgressView().controlSize(.mini) }
            Text(status.text)
                .foregroundStyle(
                    status.retry
                        ? Color(red: 0.55, green: 0.20, blue: 0.10)
                        : NotebookStyle.ink.opacity(0.75)
                )
            if status.retry {
                Button {
                    switch status.id {
                    case .transcription: retryTranscription()
                    case .speakers: retrySpeakerDetection()
                    }
                } label: {
                    Text("Retry").underline()
                }
                .buttonStyle(NotebookTextButtonStyle())
                .help(
                    status.id == .transcription
                        ? "Retry transcription" : "Retry speaker detection"
                )
                .accessibilityLabel(
                    status.id == .transcription
                        ? "Retry transcription" : "Retry speaker detection"
                )
                .disabled(editing || meeting.audio.flatMap(\.chunks).isEmpty)
            }
        }.fixedSize(horizontal: true, vertical: false)
    }

    private func retrySpeakerDetection() {
        speakerAction = true
        speakerMessage = nil
        Task {
            defer { speakerAction = false }
            switch await startSpeakers() {
            case .started: break
            case .assetsMissing:
                speakerMessage =
                    "Download the speaker model in app Settings → Transcription, then retry."
                showingTools = true
            default:
                speakerMessage =
                    "Speaker detection could not start. Check the model and try again."
                showingTools = true
            }
        }
    }

    private func retryTranscription() {
        processingAction = true
        processingMessage = nil
        Task {
            defer { processingAction = false }
            do {
                let available = try await fileOptions()
                guard let preferred = available.first else {
                    processingMessage =
                        "No transcription model is available. Check Models in app Settings."
                    showingTools = true
                    return
                }
                let saved = UserDefaults.standard.string(
                    forKey: "meetingFileModel.\(meeting.id.uuidString)"
                )
                let chosen = saved == "__apple_speech__" ? nil : saved
                selectedModel =
                    saved != nil
                        && available.contains(where: { $0.modelID == chosen })
                    ? chosen : preferred.modelID
                switch await startTranscription(selectedModel) {
                case .started: missingAppleSpeech = false
                case .assetsMissing:
                    missingAppleSpeech = selectedModel == nil
                    processingMessage =
                        "The selected model or language assets are unavailable. Check the model below."
                    showingTools = true
                default:
                    processingMessage =
                        "Transcription could not start. Check the model and language settings, then retry."
                    showingTools = true
                }
            } catch {
                processingMessage =
                    "Available transcription models could not be loaded."
                showingTools = true
            }
        }
    }

    private var transcriptResolutionInput: TranscriptResolutionInput {
        TranscriptResolutionInput(
            revision: displayedTranscript,
            revisions: meeting.transcriptRevisions,
            audioID: meeting.audioRevisionID,
            live: liveTranscript,
            diarization: meeting.diarizationRevisions?.last,
            corrections: meeting.speakerCorrections,
            audio: meeting.audio,
            meeting: meeting
        )
    }

    private var speakerOptions: [String] {
        let labels =
            (editBase?.segments ?? []).map { speakerLabel(for: $0) }
            + meeting.participants.map(\.name) + rememberedSpeakerNames
            + speakerDrafts
        return Array(Set(labels.filter { !$0.isEmpty })).sorted()
    }

    private var rememberedSpeakerNames: [String] {
        (try? JSONDecoder().decode([String].self, from: rememberedSpeakerData))
            ?? []
    }

    private func renameSpeaker(in revision: TranscriptRevision, row: SpeakerRow)
    {
        let name = speakerNameDraft.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !speakerRenameBusy, !name.isEmpty, name.count <= 200,
            let savedPeople
        else { return }
        let request = SpeakerRenameRequest(
            reference: row.reference,
            audioRevisionID: meeting.audioRevisionID,
            transcriptRevisionID: revision.id,
            name: name,
            personID: selectedPersonID,
            createSeparatePerson: createSeparatePerson,
            additionalReferences: Array(row.references.dropFirst())
        )
        speakerRenameBusy = true
        Task { @MainActor in
            do {
                _ = try await savedPeople.renameSpeaker(meeting.id, request)
                renamingSpeaker = nil
                people = (try? await savedPeople.list()) ?? people
                speakerRenameMessage = nil
            } catch SpeakerIdentityError.ambiguousPerson {
                speakerRenameMessage =
                    "Several saved people have this name. Choose a suggestion or create a separate person."
            } catch SpeakerIdentityError.staleInput {
                speakerRenameMessage =
                    "The speakers changed. Cancel and reopen the name editor."
            } catch {
                speakerRenameMessage =
                    "The speaker name could not be saved. Try again."
            }
            speakerRenameBusy = false
        }
    }

    private func beginInlineEdit() {
        editBase = meeting.transcriptRevisions.last
        titleDraft = meeting.title
        textDrafts = editBase?.segments?.map(\.text) ?? []
        speakerDrafts = editBase?.segments?.map { speakerLabel(for: $0) } ?? []
        wholeDraft = editBase?.text ?? ""
        editMessage = nil
        selectedTab = 0
        editing = true
    }

    private func saveInlineEdit() {
        let title = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        editSaving = true
        Task { @MainActor in
            if let base = editBase {
                let edit: TranscriptEdit
                if let segments = base.segments, !segments.isEmpty {
                    guard segments.count == textDrafts.count,
                        segments.count == speakerDrafts.count
                    else {
                        editMessage = "The draft could not be saved."
                        editSaving = false
                        return
                    }
                    edit = .segments(
                        segments.enumerated().map { index, segment in
                            let changed =
                                speakerDrafts[index]
                                != speakerLabel(for: segment)
                            return .init(
                                segmentID: segment.id,
                                text: textDrafts[index],
                                speakerLabel: changed
                                    ? speakerDrafts[index]
                                    : segment.unverifiedSpeakerLabel,
                                updatesSpeakerLabel: changed
                            )
                        }
                    )
                } else {
                    edit = .wholeText(wholeDraft)
                }
                switch await editTranscript(base.id, edit) {
                case .saved: editBase = nil
                case .stale:
                    editMessage =
                        "The transcript changed while you were editing. Copy your draft and reopen edit mode."
                    editSaving = false
                    return
                case .failed:
                    editMessage =
                        "The transcript could not be saved. Your draft is still here."
                    editSaving = false
                    return
                }
            }
            if title != meeting.title {
                let titleSaved = await saveTitle(title)
                if !titleSaved {
                    editMessage = "The title could not be saved. Try again."
                    editSaving = false
                    return
                }
            }
            editing = false
            editMessage = nil
            editSaving = false
        }
    }

    private func tabButton(_ title: String, icon: String, index: Int)
        -> some View
    {
        Button {
            playback?.cancelPreview()
            selectedTab = index
        } label: {
            Label(title, systemImage: icon).font(
                .system(size: 15 * visualScale, weight: .semibold)
            )
            .frame(width: 130 * visualScale).padding(.vertical, 9 * visualScale)
            .background(
                selectedTab == index
                    ? NotebookStyle.paper
                    : NotebookStyle.highlight.opacity(0.25),
                in: UnevenRoundedRectangle(
                    topLeadingRadius: 14,
                    topTrailingRadius: 14
                )
            )
            .overlay(
                UnevenRoundedRectangle(
                    topLeadingRadius: 14,
                    topTrailingRadius: 14
                ).stroke(NotebookStyle.edge.opacity(0.6))
            )
        }.buttonStyle(.plain)
    }

    private var transcriptPage: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let hasLiveText = liveTranscript?.segments.isEmpty == false
                if hasLiveText, displayedTranscript != nil, !editing {
                    Button(showingLiveTranscript ? "Show Processed Transcript" : "Show Live Transcript") {
                        showingLiveTranscript.toggle()
                    }
                    .padding(.vertical, 8)
                }
                if let revision = displayedTranscript, !showingLiveTranscript || !hasLiveText || editing {
                    if let segments = revision.segments, !segments.isEmpty {
                        if cachedResolutionInput != transcriptResolutionInput {
                            ProgressView("Preparing transcript…").padding(
                                .top,
                                16
                            )
                        } else {
                            let resolvedSegments =
                                cachedResolutionInput
                                    == transcriptResolutionInput
                                ? cachedResolvedSegments : segments
                            if resolvedSegments.contains(where: {
                                $0.originalRange == nil
                            }), meeting.recordingSession?.state != .recording,
                                meeting.recordingSession?.state != .paused
                            {
                                timestampRecoveryAction
                            }
                            if !editing
                                && cachedResolutionInput
                                    == transcriptResolutionInput
                                && !cachedDuplicateSegments.isEmpty
                            {
                                Text(
                                    "Repeated speech captured on multiple audio sources is hidden here. Edit Transcript shows all original rows."
                                )
                                .font(.caption).foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                            }
                            let passages =
                                editing
                                    || cachedResolutionInput
                                        != transcriptResolutionInput
                                ? resolvedSegments.enumerated().map {
                                    TranscriptPassages.Passage(items: [
                                        .init(
                                            index: $0.offset,
                                            segment: $0.element,
                                            speaker: ""
                                        )
                                    ])
                                }
                                : cachedPassages
                            let editSpeakerOptions =
                                editing ? speakerOptions : []
                            ForEach(passages) { passage in
                                let index = passage.first.index
                                let segment = passage.first.segment
                                HStack(alignment: .top, spacing: 12) {
                                    Text(
                                        segment.originalRange.map {
                                            Self.time($0.start)
                                        } ?? "—"
                                    ).monospacedDigit().font(
                                        .system(size: 12 * visualScale)
                                    ).lineLimit(1).minimumScaleFactor(0.8)
                                        .frame(
                                            width: 62 * visualScale,
                                            alignment: .leading
                                        )
                                        .help(
                                            segment.isTimingUncertain == true
                                                ? "Approximate timestamp recovered from matching transcript text."
                                                : "Timestamp in the original recording."
                                        )
                                    if editing
                                        && speakerDrafts.indices.contains(index)
                                        && textDrafts.indices.contains(index)
                                    {
                                        Picker(
                                            "Speaker",
                                            selection: $speakerDrafts[index]
                                        ) {
                                            ForEach(
                                                editSpeakerOptions,
                                                id: \.self
                                            ) { Text($0).tag($0) }
                                        }.labelsHidden().frame(
                                            width: 80 * visualScale
                                        ).accessibilityLabel(
                                            "Speaker for segment \(index + 1)"
                                        )
                                        TextEditor(text: $textDrafts[index])
                                            .font(
                                                .system(
                                                    size: 15 * visualScale,
                                                    design: .serif
                                                )
                                            )
                                            .notebookInput()
                                            .frame(minHeight: 55 * visualScale)
                                            .accessibilityLabel(
                                                "Transcript segment \(index + 1)"
                                            )
                                    } else {
                                        Text(
                                            passage.first.speaker.isEmpty
                                                ? speakerLabel(for: segment)
                                                : passage.first.speaker
                                        )
                                        .font(
                                            .system(
                                                size: 12 * visualScale,
                                                weight: .semibold
                                            )
                                        ).lineLimit(2)
                                        .padding(.horizontal, 6 * visualScale)
                                        .padding(.vertical, 3 * visualScale)
                                        .frame(
                                            width: 80 * visualScale,
                                            alignment: .leading
                                        )
                                        .background(
                                            Color(
                                                red: 0.79,
                                                green: 0.81,
                                                blue: 0.91
                                            ).opacity(0.65),
                                            in: RoundedRectangle(
                                                cornerRadius: 5
                                            )
                                        )
                                        Text(passage.text).font(
                                            .system(
                                                size: 15 * visualScale,
                                                design: .serif
                                            )
                                        ).textSelection(.enabled).frame(
                                            maxWidth: .infinity,
                                            alignment: .leading
                                        )
                                    }
                                }.padding(.vertical, 8 * visualScale)
                                    .overlay(alignment: .bottom) {
                                        Rectangle().fill(
                                            NotebookStyle.edge.opacity(0.22)
                                        ).frame(height: 0.5)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if !editing, let playback,
                                            let target = playback.seekTarget(
                                                for: segment,
                                                revision: revision,
                                                meeting: meeting
                                            )
                                        {
                                            playback.seek(target)
                                        }
                                    }
                            }
                        }
                    } else if editing {
                        TextEditor(text: $wholeDraft).notebookInput().frame(
                            minHeight: 120
                        ).accessibilityLabel("Transcript text")
                    } else {
                        if !revision.text.isEmpty,
                            meeting.recordingSession?.state != .recording,
                            meeting.recordingSession?.state != .paused
                        {
                            timestampRecoveryAction
                        }
                        Text(
                            revision.text.isEmpty
                                ? "No speech was detected." : revision.text
                        ).textSelection(.enabled).padding(.top, 16)
                    }
                } else if let segments = liveTranscript?.segments,
                    !segments.isEmpty
                {
                    let items = segments.enumerated().map {
                        TranscriptPassages.Item(
                            index: $0.offset,
                            segment: $0.element,
                            speaker: liveSpeakerLabel(for: $0.element)
                        )
                    }
                    ForEach(TranscriptPassages.group(items, groupUntimed: true)) { passage in
                        let segment = passage.first.segment
                        HStack(alignment: .top, spacing: 12) {
                            Text(
                                segment.originalRange.map {
                                    Self.time($0.start)
                                } ?? "—"
                            ).monospacedDigit().font(
                                .system(size: 12 * visualScale)
                            ).frame(
                                width: 62 * visualScale,
                                alignment: .leading
                            )
                            .help(
                                segment.isTimingUncertain == true
                                    ? "Approximate timestamp recovered from matching transcript text."
                                    : "Timestamp in the original recording."
                            )
                            Text(passage.first.speaker).font(
                                .system(
                                    size: 12 * visualScale,
                                    weight: .semibold
                                )
                            ).frame(
                                width: 80 * visualScale,
                                alignment: .leading
                            )
                            Text(segment.originalRange == nil ? LiveTranscriptText.paragraphs(passage.text) : passage.text).font(
                                .system(size: 15 * visualScale, design: .serif)
                            ).textSelection(.enabled)
                        }.padding(.vertical, 8 * visualScale)
                    }
                } else if effectiveLiveStatus != nil {
                    if effectiveLiveStatus?.tracks.isEmpty == true
                        && effectiveLiveStatus?.storageUnavailable == false
                    {
                        Text("Live transcription is off.").foregroundStyle(
                            .secondary
                        ).padding(.top, 16)
                    } else if effectiveLiveStatus?.storageUnavailable == false
                        && effectiveLiveStatus?.tracks.values.contains(where: {
                            $0.state == .failed || $0.state == .unavailable
                                || $0.hypothesis != nil
                        }) != true
                    {
                        Text("Listening for speech…").foregroundStyle(
                            .secondary
                        ).padding(.top, 16)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("No transcript yet").font(.headline)
                        if let job = meeting.jobs.last,
                            job.state == .queued || job.state == .running
                        {
                            Text("Transcription is in progress.")
                                .foregroundStyle(.secondary)
                            if let progress = job.progress {
                                ProgressView(value: progress)
                            }
                        } else {
                            Text(
                                meeting.jobs.last?.state == .failed
                                    ? "Transcription failed. Try again or check Meeting Settings."
                                    : "This recording has not been transcribed yet."
                            ).foregroundStyle(.secondary)
                        }
                        if meeting.jobs.last?.state != .queued
                            && meeting.jobs.last?.state != .running
                            && !meeting.audio.flatMap(\.chunks).isEmpty
                        {
                            Button("Transcribe Recording") {
                                retryTranscription()
                            }
                            .disabled(
                                processingAction || startingProcessing
                                    || meeting.recordingSession?.state
                                        == .recording
                                    || meeting.recordingSession?.state
                                        == .paused
                            )
                        }
                        if let processingMessage {
                            Text(processingMessage).foregroundStyle(.orange)
                        }
                        Button("Meeting Settings…") { showingTools = true }
                    }.padding(.top, 24)
                }
                if let liveStatus = effectiveLiveStatus {
                    if liveStatus.storageUnavailable {
                        Text(
                            "Live transcription is unavailable. The audio is still being recorded."
                        ).foregroundStyle(.orange).padding(.vertical, 8)
                    } else {
                        if liveNotice.meetingID == meeting.id,
                            !liveNotice.visibleSources.isEmpty
                        {
                            HStack(alignment: .top) {
                                Text(
                                    "\(liveNoticeSourceNames) live transcription is unavailable or interrupted. Check the live model and language assets; audio is still being recorded."
                                )
                                Button {
                                    liveNotice.dismiss()
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.plain).accessibilityLabel(
                                    "Dismiss live transcription warning"
                                )
                            }.foregroundStyle(.orange).padding(.vertical, 8)
                        }
                        ForEach(meeting.audio) { source in
                            if liveStatus.tracks[source.id]?.persistenceFailed
                                == true
                            {
                                Text(
                                    "\(source.kind == "microphone" ? "Microphone" : "Meeting audio") live text could not be saved. The audio is still being recorded."
                                )
                                .foregroundStyle(.orange).padding(.vertical, 8)
                            }
                        }
                    }
                    if liveLoadFailed {
                        Text(
                            "Live text could not be read. The audio is still being recorded."
                        ).foregroundStyle(.orange).padding(.vertical, 8)
                    }
                    if !liveStatus.speakerTracks.isEmpty {
                        let snapshots = Array(liveStatus.speakerTracks.values)
                        let count = snapshots.compactMap { $0.windows.last }
                            .flatMap(\.turns).compactMap(\.speakerID)
                        let summary =
                            snapshots.contains(where: {
                                $0.state == .unavailable
                            })
                            ? "Live speaker detection unavailable — check the speaker model in Settings."
                            : snapshots.contains(where: { $0.state == .loading }
                            )
                                ? "Preparing speaker detection…"
                                : snapshots.contains(where: {
                                    $0.state == .delayed
                                })
                                    ? "Speaker detection is catching up."
                                    : snapshots.contains(where: {
                                        $0.droppedWindows > 0
                                    })
                                        ? "Some live speaker audio was skipped; the saved recording is intact."
                                        : count.isEmpty
                                            ? "Listening for speakers…"
                                            : "Speaker detection active · \(Set(count).count) in recent audio"
                        Text(summary).font(.caption).foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    }
                    ForEach(meeting.audio) { source in
                        if let hypothesis = liveStatus.tracks[source.id]?
                            .hypothesis, !hypothesis.text.isEmpty
                        {
                            HStack(alignment: .top, spacing: 12) {
                                Text("Draft").font(.caption).frame(
                                    width: 62 * visualScale,
                                    alignment: .leading
                                )
                                Text(
                                    source.kind == "microphone"
                                        ? "Mic" : "Audio"
                                ).font(.caption.weight(.semibold)).frame(
                                    width: 80 * visualScale,
                                    alignment: .leading
                                )
                                Text(hypothesis.text).font(
                                    .system(
                                        size: 15 * visualScale,
                                        design: .serif
                                    )
                                ).foregroundStyle(.secondary)
                            }.padding(.vertical, 8 * visualScale)
                        }
                    }
                }
            }.padding(.top, 8)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var timestampRecoveryAction: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                "Some transcript timestamps are unavailable. Retranscription creates a new version; the current text remains available in transcript versions."
            ).font(.caption).foregroundStyle(.secondary)
            Button("Retranscribe for timestamps") {
                processingAction = true
                Task {
                    defer { processingAction = false }
                    do {
                        guard let model = try await fileOptions().first else {
                            processingMessage =
                                "No transcription model is available. Check Models in Settings."
                            return
                        }
                        switch await startTranscription(model.modelID) {
                        case .started: processingMessage = nil
                        case .assetsMissing:
                            processingMessage =
                                "The default model or language assets are unavailable. Check Models and language settings."
                        case .unsupportedLanguage, .restrictionUnavailable:
                            processingMessage =
                                "The default model cannot use the current language settings. Choose a model in Meeting Settings."
                        case .unavailable, .checkpointIncompatible, .failed:
                            processingMessage =
                                "Transcription could not start. Check the model in Meeting Settings."
                        }
                    } catch {
                        processingMessage =
                            "Transcription models could not be loaded. Check Models in Settings."
                    }
                }
            }.disabled(
                editing || processingAction
                    || meeting.audio.flatMap(\.chunks).isEmpty
                    || meeting.jobs.contains(where: {
                        $0.state == .queued || $0.state == .running
                    })
            )
            if let processingMessage {
                Text(processingMessage).font(.caption).foregroundStyle(.orange)
            }
        }.padding(.vertical, 8)
    }

    private var speakersPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Speakers").font(
                        .system(size: 22, weight: .bold, design: .serif)
                    )
                    Spacer()
                    if savedPeople != nil {
                        Button("Saved people") { showingSavedPeople = true }
                            .buttonStyle(NotebookTextButtonStyle())
                    }
                }
                Text(
                    "Listen to up to 4 seconds from the recording to identify a voice, then rename the speaker."
                )
                .font(.callout).foregroundStyle(NotebookStyle.ink.opacity(0.75))
                if let revision = displayedTranscript,
                    !cachedSpeakerRows.isEmpty
                {
                    speakerControls(
                        revision: revision,
                        segments: cachedResolvedSegments
                    )
                } else {
                    Text(
                        "No speakers identified yet. Use Detect Speakers in Meeting Settings."
                    )
                    .font(.callout)
                }
            }.padding(.vertical, 16)
        }.frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .topLeading
        )
        .task {
            if let savedPeople {
                people = (try? await savedPeople.list()) ?? []
            }
        }
        .sheet(
            isPresented: $showingSavedPeople,
            onDismiss: {
                Task {
                    if let savedPeople {
                        people = (try? await savedPeople.list()) ?? people
                    }
                }
            }
        ) {
            if let savedPeople { SavedPeopleView(actions: savedPeople) }
        }
    }

    private func speakerControls(
        revision: TranscriptRevision,
        segments: [TimedTranscriptSegment]
    ) -> some View {
        let rows = cachedSpeakerRows
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(rows) { row in
                let label = row.label
                let sample = playback?.bestSample(
                    in: row.segments,
                    revision: revision,
                    meeting: meeting
                )
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "person.wave.2").font(.title3)
                        if renamingSpeaker == row.id {
                            speakerNameEditor(revision: revision, row: row)
                        } else {
                            Text(label).font(
                                .system(size: 16, weight: .semibold)
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { beginSpeakerRename(row) }
                            .help("Double-click to rename this speaker")
                        }
                        Spacer(minLength: 0)
                        Button {
                            if let sample {
                                playback?.previewSample(
                                    for: sample,
                                    revision: revision,
                                    meeting: meeting
                                )
                            }
                        } label: {
                            Label("Play sample", systemImage: "play.fill")
                        }
                        .buttonStyle(NotebookTextButtonStyle())
                        .disabled(sample == nil || trimBusy)
                        .accessibilityLabel("Play voice sample for \(label)")
                        if renamingSpeaker == row.id {
                            Button("Save") {
                                renameSpeaker(in: revision, row: row)
                            }
                            .buttonStyle(NotebookTextButtonStyle())
                            .disabled(
                                speakerRenameBusy
                                    || speakerNameDraft.trimmingCharacters(
                                        in: .whitespacesAndNewlines
                                    ).isEmpty || speakerNameDraft.count > 200
                            )
                            Button("Cancel") { cancelSpeakerRename() }
                                .buttonStyle(NotebookTextButtonStyle())
                                .disabled(speakerRenameBusy)
                        } else {
                            Button("Rename") { beginSpeakerRename(row) }
                                .buttonStyle(NotebookTextButtonStyle())
                                .disabled(speakerRenameBusy)
                                .accessibilityLabel("Rename \(label)")
                        }
                    }
                    // Keep the editor's dropdown above this row's status captions.
                    .zIndex(renamingSpeaker == row.id ? 1 : 0)
                    if rows.filter({ $0.label == label }).count > 1,
                        let source = meeting.audio.first(where: {
                            $0.id == row.reference.sourceID
                        })
                    {
                        Text(
                            source.kind == "microphone"
                                ? "Microphone" : "Application audio"
                        )
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    if let binding = meeting.speakerNames?.last(where: {
                        row.references.contains($0.reference)
                            && $0.audioRevisionID == meeting.audioRevisionID
                    }) {
                        Text(binding.status.message).font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if renamingSpeaker == row.id, let speakerRenameMessage {
                        Text(speakerRenameMessage).font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 12)
                .zIndex(renamingSpeaker == row.id ? 1 : 0)
                Divider()
            }
        }.padding(.vertical, 10)
    }

    private struct SpeakerNameSuggestion: Identifiable {
        let id: String
        let name: String
        let title: String
        let personID: UUID?
    }

    private var speakerNameSuggestions: [SpeakerNameSuggestion] {
        let query = speakerNameDraft.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        let saved = people.map {
            SpeakerNameSuggestion(
                id: $0.id.uuidString,
                name: $0.name,
                title: savedPersonTitle($0),
                personID: $0.id
            )
        }
        let remembered = Set(rememberedSpeakerNames).filter { name in
            !people.contains {
                $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
            }
        }.map {
            SpeakerNameSuggestion(
                id: "remembered:\($0)",
                name: $0,
                title: $0,
                personID: nil
            )
        }
        return (saved + remembered).filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
        }.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    private func speakerNameEditor(
        revision: TranscriptRevision,
        row: SpeakerRow
    ) -> some View {
        TextField("Speaker name", text: $speakerNameDraft)
            .notebookInput()
            .focused($speakerNameFocused)
            .onChange(of: speakerNameDraft) { _, value in
                highlightedSpeakerSuggestion = nil
                if let id = selectedPersonID,
                    people.first(where: { $0.id == id })?.name != value
                {
                    selectedPersonID = nil
                }
            }
            .accessibilityLabel("Name for \(row.label)")
            .accessibilityHint(
                "Type a name or choose a saved person. Press Return to save."
            )
            .onKeyPress(.downArrow) { moveSpeakerSuggestion(by: 1) }
            .onKeyPress(.upArrow) { moveSpeakerSuggestion(by: -1) }
            .onSubmit {
                if let suggestion = speakerNameSuggestions.first(where: {
                    $0.id == highlightedSpeakerSuggestion
                }) {
                    chooseSpeakerSuggestion(suggestion)
                }
                renameSpeaker(in: revision, row: row)
            }
            .onExitCommand { cancelSpeakerRename() }
            .frame(width: 260)
            .overlay(alignment: .topLeading) {
                GeometryReader { field in
                    if speakerNameFocused {
                        VStack(alignment: .leading, spacing: 0) {
                            if !speakerNameSuggestions.isEmpty {
                                ScrollView {
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        ForEach(speakerNameSuggestions) { suggestion in
                                            Button {
                                                chooseSpeakerSuggestion(suggestion)
                                            } label: {
                                                HStack {
                                                    Text(suggestion.title)
                                                    Spacer(minLength: 4)
                                                    if suggestion.personID != nil
                                                        && suggestion.personID
                                                            == selectedPersonID
                                                    {
                                                        Image(systemName: "checkmark")
                                                            .font(.caption)
                                                    }
                                                }
                                                .padding(.horizontal, 12).padding(
                                                    .vertical,
                                                    7
                                                )
                                                .contentShape(Rectangle())
                                                .background(
                                                    highlightedSpeakerSuggestion
                                                        == suggestion.id
                                                        ? NotebookStyle.highlight
                                                        : .clear
                                                )
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel(
                                                "Use \(suggestion.title)"
                                            )
                                        }
                                    }
                                }
                                .frame(
                                    height: min(
                                        CGFloat(speakerNameSuggestions.count) * 32,
                                        160
                                    )
                                )
                                Divider()
                            }
                            Text("Press Return to save this name")
                                .font(.caption).foregroundStyle(.secondary)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                            if people.contains(where: {
                                $0.name.localizedCaseInsensitiveCompare(
                                    speakerNameDraft.trimmingCharacters(
                                        in: .whitespacesAndNewlines
                                    )
                                ) == .orderedSame
                            }) {
                                Toggle(
                                    "Create a separate person",
                                    isOn: $createSeparatePerson
                                )
                                .toggleStyle(.checkbox)
                                .font(.caption)
                                .padding(.horizontal, 12).padding(.bottom, 8)
                                .onChange(of: createSeparatePerson) { _, separate in
                                    if separate { selectedPersonID = nil }
                                }
                            }
                        }
                        .background(
                            NotebookStyle.paper,
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10).stroke(
                                NotebookStyle.edge.opacity(0.65)
                            )
                        )
                        .shadow(color: NotebookStyle.ink.opacity(0.16), radius: 8, y: 4)
                        .fixedSize(horizontal: false, vertical: true)
                        // Position from the field's bounds so the suggestions never
                        // cover the editable text or intercept clicks on it.
                        .offset(y: field.size.height + 6)
                    }
                }
            }
        .disabled(speakerRenameBusy)
    }

    private func chooseSpeakerSuggestion(_ suggestion: SpeakerNameSuggestion) {
        speakerNameDraft = suggestion.name
        selectedPersonID = suggestion.personID
        createSeparatePerson = false
        highlightedSpeakerSuggestion = nil
        speakerNameFocused = true
    }

    private func moveSpeakerSuggestion(by offset: Int) -> KeyPress.Result {
        let suggestions = speakerNameSuggestions
        guard !suggestions.isEmpty else { return .ignored }
        let current = suggestions.firstIndex {
            $0.id == highlightedSpeakerSuggestion
        }
        let next =
            current.map {
                ($0 + offset + suggestions.count) % suggestions.count
            } ?? (offset > 0 ? 0 : suggestions.count - 1)
        highlightedSpeakerSuggestion = suggestions[next].id
        return .handled
    }

    private func savedPersonTitle(_ person: SavedPerson) -> String {
        people.filter { $0.name == person.name }.count > 1
            ? "\(person.name) (\(person.id.uuidString.prefix(4)))" : person.name
    }

    private func beginSpeakerRename(_ row: SpeakerRow) {
        guard !speakerRenameBusy else { return }
        highlightedSpeakerSuggestion = nil
        speakerNameDraft = row.label
        selectedPersonID = row.personID
        createSeparatePerson = false
        speakerRenameMessage = nil
        renamingSpeaker = row.id
        speakerNameFocused = true
    }

    private func cancelSpeakerRename() {
        guard !speakerRenameBusy else { return }
        renamingSpeaker = nil
        speakerRenameMessage = nil
        speakerNameFocused = false
    }

    private func liveSpeakerLabel(for segment: TimedTranscriptSegment) -> String
    {
        if let source = segment.sourceID, let range = segment.originalRange,
            let windows = effectiveLiveStatus?.speakerTracks[source]?.windows,
            let window = windows.first(where: {
                $0.range.start <= range.start && $0.range.end >= range.end
            })
        {
            let overlaps = window.turns.filter {
                $0.speakerID != nil && $0.originalRange.end > range.start
                    && $0.originalRange.start < range.end
            }
            let ids = Set(overlaps.compactMap(\.speakerID))
            if ids.count == 1, let id = ids.first {
                var ordered: [UUID] = []
                for turn in window.turns.sorted(by: {
                    $0.originalRange.start < $1.originalRange.start
                }) {
                    if let speaker = turn.speakerID, !ordered.contains(speaker)
                    {
                        ordered.append(speaker)
                    }
                }
                if let index = ordered.firstIndex(of: id) {
                    return "Speaker \(index + 1) (window)"
                }
            }
        }
        return meeting.audio.first(where: { $0.id == segment.sourceID })?.kind
            == "microphone" ? "Mic" : "Audio"
    }

    private func speakerLabel(for segment: TimedTranscriptSegment) -> String {
        cachedSpeakerIndex?.label(for: segment) ?? segment
            .unverifiedSpeakerLabel ?? "Audio"
    }

    private var playbackBar: some View {
        HStack(spacing: 12) {
            if let playback, !meeting.audio.isEmpty {
                Button {
                    playback.toggle()
                } label: {
                    Image(
                        systemName: playback.isPlaying
                            ? "pause.fill" : "play.fill"
                    ).font(.title3).frame(width: 38, height: 34)
                }
                .accessibilityLabel(
                    playback.isPlaying ? "Pause playback" : "Play recording"
                )
                .disabled(playback.state != .ready || trimBusy)
                Text(
                    "\(Self.time(playback.position)) / \(Self.time(playback.duration))"
                ).font(.system(size: 12)).monospacedDigit().fixedSize()
                GeometryReader { geometry in
                    let handleInset = min(5, geometry.size.width / 2)
                    ZStack(alignment: .leading) {
                        Color.clear
                        if !playback.waveform.isEmpty {
                            Canvas { context, size in
                                let samples = playback.waveform
                                let width = size.width / CGFloat(samples.count)
                                for (index, sample) in samples.enumerated() {
                                    let height = max(
                                        2,
                                        CGFloat(sample.squareRoot())
                                            * size.height * 0.9
                                    )
                                    let rect = CGRect(
                                        x: CGFloat(index) * width,
                                        y: (size.height - height) / 2,
                                        width: max(1, width * 0.6),
                                        height: height
                                    )
                                    context.fill(
                                        Path(
                                            roundedRect: rect,
                                            cornerRadius: 1
                                        ),
                                        with: .color(
                                            Double(index)
                                                / Double(samples.count)
                                                <= playback.position
                                                / max(playback.duration, 0.001)
                                                ? .orange
                                                : NotebookStyle.ink.opacity(
                                                    0.45
                                                )
                                        )
                                    )
                                }
                            }.padding(.horizontal, handleInset)
                                .accessibilityHidden(true).allowsHitTesting(
                                    false
                                )
                        } else {
                            Rectangle().fill(NotebookStyle.ink.opacity(0.2))
                                .frame(height: 2).padding(
                                    .horizontal,
                                    handleInset
                                ).allowsHitTesting(false)
                        }
                        if trimming {
                            ForEach([true, false], id: \.self) { isStart in
                                let value = isStart ? trimStart : trimEnd
                                Capsule().fill(NotebookStyle.leather).frame(
                                    width: 10,
                                    height: 34
                                )
                                .position(
                                    x: handleInset + max(
                                        0,
                                        geometry.size.width - 2 * handleInset
                                    ) * value / max(playback.duration, 0.001),
                                    y: geometry.size.height / 2
                                )
                                .allowsHitTesting(false)
                            }
                        }
                    }.overlay {
                        WaveformMouseTarget(inset: handleInset) {
                            fraction,
                            finished in
                            let time = min(
                                max(0, fraction * playback.duration),
                                playback.duration
                            )
                            if trimming {
                                if draggingTrimStart == nil {
                                    draggingTrimStart =
                                        abs(time - trimStart)
                                        <= abs(time - trimEnd)
                                }
                                if draggingTrimStart == true {
                                    trimStart = max(
                                        0,
                                        min(time, trimEnd - 0.01)
                                    )
                                } else {
                                    trimEnd = min(
                                        playback.duration,
                                        max(time, trimStart + 0.01)
                                    )
                                }
                                playback.previewTrim(
                                    start: trimStart,
                                    end: trimEnd,
                                    isStart: draggingTrimStart == true,
                                    finished: finished
                                )
                            } else {
                                playback.seek(time)
                            }
                            if finished { draggingTrimStart = nil }
                        }.accessibilityHidden(true)
                    }
                }.frame(height: 36)
                    .accessibilityRepresentation {
                        if trimming {
                            HStack {
                                Slider(
                                    value: Binding(
                                        get: { trimStart },
                                        set: {
                                            trimStart = $0
                                            playback.previewTrim(
                                                start: trimStart,
                                                end: trimEnd,
                                                isStart: true
                                            )
                                        }
                                    ),
                                    in: 0...max(0, trimEnd - 0.01),
                                    onEditingChanged: { editing in
                                        if !editing {
                                            playback.previewTrim(
                                                start: trimStart,
                                                end: trimEnd,
                                                isStart: true,
                                                finished: true
                                            )
                                        }
                                    }
                                )
                                .accessibilityLabel("Trim start")
                                .accessibilityValue(Self.time(trimStart))
                                Slider(
                                    value: Binding(
                                        get: { trimEnd },
                                        set: {
                                            trimEnd = $0
                                            playback.previewTrim(
                                                start: trimStart,
                                                end: trimEnd,
                                                isStart: false
                                            )
                                        }
                                    ),
                                    in: min(
                                        playback.duration,
                                        trimStart + 0.01
                                    )...max(playback.duration, 0.001),
                                    onEditingChanged: { editing in
                                        if !editing {
                                            playback.previewTrim(
                                                start: trimStart,
                                                end: trimEnd,
                                                isStart: false,
                                                finished: true
                                            )
                                        }
                                    }
                                )
                                .accessibilityLabel("Trim end")
                                .accessibilityValue(Self.time(trimEnd))
                            }
                        } else {
                            Slider(
                                value: Binding(
                                    get: { playback.position },
                                    set: { playback.seek($0) }
                                ),
                                in: 0...max(playback.duration, 0.001)
                            )
                            .accessibilityLabel("Playback position")
                            .accessibilityValue(Self.time(playback.position))
                        }
                    }
                    .disabled(playback.state != .ready || trimBusy)
                if !trimming {
                    Button {
                        showingPlaybackSettings.toggle()
                    } label: {
                        Label(
                            "\(playback.rate.formatted(.number.precision(.fractionLength(0...2))))×",
                            systemImage: "speaker.wave.2"
                        )
                        .monospacedDigit()
                    }
                    .buttonStyle(PlaybackSettingsButtonStyle())
                    .accessibilityLabel("Playback settings")
                    .accessibilityValue(
                        "Speed \(playback.rate.formatted()) times, volume \(Int((playback.volumeBoost * 100).rounded())) percent"
                    )
                    .help("Playback speed and volume")
                    .disabled(playback.state != .ready || trimBusy)
                    .popover(
                        isPresented: $showingPlaybackSettings,
                        arrowEdge: .bottom
                    ) {
                        PlaybackSettingsView(playback: playback)
                    }
                    Rectangle().fill(NotebookStyle.edge).frame(
                        width: 1,
                        height: 22
                    ).accessibilityHidden(true)
                }
                if playback.state == .failed {
                    Text(playback.failureMessage ?? "Audio unavailable").font(
                        .caption
                    )
                }
            } else {
                Text("No audio available").font(.caption).foregroundStyle(
                    .secondary
                )
                Spacer()
            }
            if trimming, let playback, let audioID = meeting.audioRevisionID {
                Button("Cancel") {
                    playback.cancelPreview()
                    draggingTrimStart = nil
                    trimming = false
                }.buttonStyle(NotebookButtonStyle()).disabled(trimBusy)
                Button(trimBusy ? "Trimming…" : "Trim") {
                    playback.cancelPreview()
                    draggingTrimStart = nil
                    trimBusy = true
                    let offset = meeting.activeRange?.start ?? 0
                    Task {
                        let ok = await setAudioSelection(
                            meeting.audioSelection?.id,
                            audioID,
                            AudioRange(
                                start: offset + trimStart,
                                end: offset + trimEnd
                            )
                        )
                        trimBusy = false
                        trimError = !ok
                        if ok { trimming = false }
                    }
                }.buttonStyle(
                    MeetingSettingsDoneStyle(
                        fontSize: 12 * visualScale,
                        horizontalPadding: 18
                    )
                )
                .disabled(
                    trimBusy || trimEnd <= trimStart || playback.state != .ready
                )
            } else {
                Button {
                    playback?.cancelPreview()
                    trimStart = 0
                    trimEnd = playback?.duration ?? 0
                    trimError = false
                    trimming = true
                } label: {
                    Label("Trim", systemImage: "scissors")
                }
                .buttonStyle(NotebookTextButtonStyle())
                .help("Trim recording")
                .accessibilityLabel("Trim recording")
                .disabled(
                    meeting.audioRevisionID == nil || playback?.state != .ready
                        || (playback?.duration ?? 0) <= 0.01
                        || meeting.recordingSession?.state == .recording
                        || meeting.recordingSession?.state == .paused
                )
            }
            if trimError { Text("Trim failed").foregroundStyle(.red) }
        }.padding(12).background(
            NotebookStyle.paper.opacity(0.8),
            in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12).stroke(
                NotebookStyle.edge.opacity(0.55)
            ).allowsHitTesting(false)
        )
    }

    private var meetingSettings: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Meeting settings")
                    .font(.system(size: 40, weight: .bold, design: .serif))
                Text("Preferences for this meeting")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(NotebookStyle.ink.opacity(0.72))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 44)
            .padding(.top, 54)
            .padding(.bottom, 20)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let languages {
                        VStack(alignment: .leading, spacing: 10) {
                            Toggle(
                                isOn: Binding(
                                    get: { languages.usesDefaults },
                                    set: { value in
                                        Task {
                                            await languages.setUsesDefaults(
                                                value
                                            )
                                        }
                                    }
                                )
                            ) {
                                Text("Use app language defaults").font(
                                    .system(size: 21, weight: .semibold)
                                ).frame(
                                    maxWidth: .infinity,
                                    alignment: .leading
                                )
                            }
                            .toggleStyle(.switch).tint(
                                Color(red: 0.29, green: 0.49, blue: 0.08)
                            )
                            .disabled(languages.saving)
                            if languages.usesDefaults {
                                Text(
                                    "Current language: "
                                        + (languages.selected.isEmpty
                                            ? "Automatic (system language)"
                                            : languages.selected.map(
                                                LanguageSelector.displayName
                                            ).joined(separator: ", "))
                                )
                                .foregroundStyle(NotebookStyle.ink.opacity(0.72))
                            }
                            if !languages.usesDefaults {
                                LanguageSelector(
                                    notebookStyle: true,
                                    selected: languages.selected
                                ) { values in
                                    Task { await languages.update(values) }
                                }
                                .disabled(languages.saving)
                            }
                            if languages.error {
                                Text("Language preferences could not be saved.")
                                    .foregroundStyle(.red)
                            }
                        }
                        meetingSettingsDivider
                    }
                    MeetingSettingsSection(
                        title: "Transcription model",
                        subtitle:
                            "Choose the speech-to-text model for this meeting."
                    ) {
                        MeetingSettingsModelPicker(
                            title: "Transcription model",
                            selection: selectedModel,
                            options: models.map { ($0.modelID, $0.name) }
                        ) { value in
                            selectedModel = value
                            processingMessage = nil
                            missingAppleSpeech = false
                            UserDefaults.standard.set(
                                value ?? "__apple_speech__",
                                forKey:
                                    "meetingFileModel.\(meeting.id.uuidString)"
                            )
                        }
                        .disabled(models.isEmpty || processingAction)
                        if let job = meeting.jobs.last,
                            job.state == .queued || job.state == .running
                        {
                            Button {
                                processingAction = true
                                Task {
                                    if !(await cancelTranscription(job.id)) {
                                        processingMessage =
                                            "Transcription could not be cancelled. Try again."
                                    }
                                    processingAction = false
                                }
                            } label: {
                                Label(
                                    "Cancel Transcription",
                                    systemImage: "xmark.circle"
                                )
                            }
                            .disabled(processingAction)
                        } else if !meeting.audio.flatMap(\.chunks).isEmpty {
                            HStack(spacing: 16) {
                                Button {
                                    processingAction = true
                                    Task {
                                        switch await startTranscription(
                                            selectedModel
                                        ) {
                                        case .started:
                                            processingMessage = nil
                                            missingAppleSpeech = false
                                        case .assetsMissing:
                                            missingAppleSpeech =
                                                selectedModel == nil
                                            processingMessage =
                                                selectedModel == nil
                                                ? "Apple Speech language assets are missing."
                                                : "The selected model is unavailable. Check Models in app Settings."
                                        case .unsupportedLanguage:
                                            processingMessage =
                                                "The selected model does not support this language."
                                        case .restrictionUnavailable:
                                            processingMessage =
                                                "Choose one language or use the system language."
                                        case .unavailable:
                                            processingMessage =
                                                "The selected transcription engine is unavailable."
                                        case .checkpointIncompatible:
                                            processingMessage =
                                                "The checkpoint is incompatible. Restart transcription."
                                        case .failed:
                                            processingMessage =
                                                "Transcription could not be started. The saved audio and previous transcript are unchanged."
                                        }
                                        processingAction = false
                                    }
                                } label: {
                                    Label(
                                        meeting.transcriptRevisions.isEmpty
                                            ? "Transcribe recording"
                                            : "Rerun transcription",
                                        systemImage:
                                            "arrow.triangle.2.circlepath"
                                    )
                                }
                                .disabled(
                                    models.isEmpty || processingAction
                                        || startingProcessing || editing
                                        || meeting.recordingSession?.state
                                            == .recording
                                        || meeting.recordingSession?.state
                                            == .paused
                                )
                                if !meeting.transcriptRevisions.isEmpty {
                                    Text(
                                        "Creates a new transcript version."
                                    ).font(.system(size: 15)).foregroundStyle(
                                        .secondary
                                    )
                                }
                            }
                        }
                        if let processingMessage {
                            Text(processingMessage).foregroundStyle(.orange)
                        }
                        if missingAppleSpeech && selectedModel == nil {
                            Button("Download Language Assets and Transcribe") {
                                processingAction = true
                                Task {
                                    if await installSpeech(),
                                        await startTranscription(nil)
                                            == .started
                                    {
                                        processingMessage = nil
                                        missingAppleSpeech = false
                                    } else {
                                        processingMessage =
                                            "Language assets could not be prepared or transcription could not start."
                                    }
                                    processingAction = false
                                }
                            }.disabled(
                                processingAction || startingProcessing
                                    || editing
                                    || meeting.recordingSession?.state
                                        == .recording
                                    || meeting.recordingSession?.state
                                        == .paused
                            )
                        }
                    }
                    meetingSettingsDivider
                    MeetingSettingsSection(
                        title: "Speaker detection model",
                        subtitle:
                            "Choose the model to identify and label speakers."
                    ) {
                        MeetingSettingsModelPicker(
                            title: "Speaker detection model",
                            selection: "community-1",
                            options: [
                                (
                                    "community-1",
                                    "Community-1 speaker diarization"
                                )
                            ]
                        ) { _ in }
                        .help(
                            "The speaker model can be downloaded in app Settings → Transcription."
                        )
                        if let job = meeting.diarizationJobs?.last,
                            job.state == .queued || job.state == .running
                        {
                            ProgressView("Detecting speakers…")
                            Button("Cancel Speaker Detection") {
                                speakerAction = true
                                Task {
                                    if !(await cancelSpeakers(job.id)) {
                                        speakerMessage =
                                            "Speaker detection could not be cancelled. Try again."
                                    }
                                    speakerAction = false
                                }
                            }.disabled(speakerAction)
                        } else if !meeting.audio.flatMap(\.chunks).isEmpty {
                            Button {
                                speakerAction = true
                                Task {
                                    switch await startSpeakers() {
                                    case .started: speakerMessage = nil
                                    case .assetsMissing:
                                        speakerMessage =
                                            "Download the speaker model in app Settings → Transcription first."
                                    default:
                                        speakerMessage =
                                            "Speaker detection could not start. The recording and previous results are unchanged."
                                    }
                                    speakerAction = false
                                }
                            } label: {
                                Label(
                                    meeting.diarizationRevisions?.isEmpty
                                        == false
                                        ? "Rerun speaker detection"
                                        : "Detect speakers",
                                    systemImage: "person.2"
                                )
                            }
                            .disabled(
                                speakerAction || startingProcessing || editing
                                    || meeting.recordingSession?.state
                                        == .recording
                                    || meeting.recordingSession?.state
                                        == .paused
                            )
                            if meeting.diarizationJobs?.last?.state == .failed {
                                Text(
                                    "Speaker detection failed. You can try again."
                                ).foregroundStyle(.secondary)
                            }
                        }
                        if let speakerMessage {
                            Text(speakerMessage).foregroundStyle(.orange)
                        }
                    }
                }
                .padding(.horizontal, 44).padding(.top, 4).padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
            meetingSettingsDivider.padding(.horizontal, 38)
            HStack {
                Text("Applies to this meeting only")
                    .font(.system(size: 16))
                    .foregroundStyle(NotebookStyle.ink.opacity(0.72))
                Spacer()
                Button("Done") { showingTools = false }
                    .buttonStyle(MeetingSettingsDoneStyle())
                    .keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 44).padding(.vertical, 23)
        }
        .font(.system(size: 17))
        .foregroundStyle(NotebookStyle.ink)
        .buttonStyle(MeetingSettingsRerunStyle())
        .background {
            Image("QuietMeetingSettings")
                .resizable()
                .accessibilityHidden(true)
        }
        .background(SettingsWindowSurface())
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .preferredColorScheme(.light)
        .task(id: meeting.id) {
            await languages?.load()
            do {
                let available = try await fileOptions()
                let saved = UserDefaults.standard.string(
                    forKey: "meetingFileModel.\(meeting.id.uuidString)"
                )
                let chosen = saved == "__apple_speech__" ? nil : saved
                selectedModel =
                    saved != nil
                        && available.contains(where: { $0.modelID == chosen })
                    ? chosen : available.first?.modelID
                models = available
            } catch {
                processingMessage =
                    "Available transcription models could not be loaded."
            }
        }
    }

    private var meetingSettingsDivider: some View {
        Rectangle()
            .fill(NotebookStyle.edge.opacity(0.55))
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private static func time(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let seconds = Int(min(max(0, value + 0.000_001), 3_153_600_000))
        return String(
            format: "%02d:%02d:%02d",
            seconds / 3600,
            (seconds / 60) % 60,
            seconds % 60
        )
    }

    private func chooseExport(ext: String, audio: Bool, timed: Bool) {
        guard !exporting else { return }
        exporting = true
        exportMessage = nil
        exportTask = Task { @MainActor in
            defer {
                exporting = false
                exportTask = nil
            }
            guard
                let destination = await chooseExportDestination(
                    meeting.title,
                    ext
                )
            else { return }
            defer { destination.finish() }
            guard !Task.isCancelled else { return }
            exportMessage =
                audio
                ? await exportAudio(
                    exportOriginal,
                    exportSourceID,
                    destination.url
                ) : await exportTranscript(timed, destination.url)
        }
    }
}

#Preview("Meeting detail") {
    NavigationStack {
        MeetingDetailView(
            meeting: Meeting(
                id: UUID(),
                title: "Design review",
                createdAt: .now
            )
        )
    }
}

/// A dedicated mouse target keeps waveform clicks and drags independent from
/// decorative layers and the separate accessibility representation.
private struct WaveformMouseTarget: NSViewRepresentable {
    var inset: CGFloat
    var onChange: (Double, Bool) -> Void
    func makeNSView(context: Context) -> MouseView { MouseView() }
    func updateNSView(_ view: MouseView, context: Context) {
        view.inset = inset
        view.onChange = onChange
    }

    final class MouseView: NSView {
        var onChange: ((Double, Bool) -> Void)?
        var inset: CGFloat = 0
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            send(event, finished: false)
        }
        override func mouseDragged(with event: NSEvent) {
            send(event, finished: false)
        }
        override func mouseUp(with event: NSEvent) {
            send(event, finished: true)
        }
        private func send(_ event: NSEvent, finished: Bool) {
            let location = convert(event.locationInWindow, from: nil)
            let edge = min(max(inset, 0), bounds.width / 2)
            let span = max(bounds.width - edge * 2, 1)
            onChange?(
                Double(min(max((location.x - edge) / span, 0), 1)),
                finished
            )
        }
    }
}

private struct PlaybackSettingsView: View {
    let playback: PlaybackModel

    @FocusState private var focusedRate: Double?
    private var percentage: Int { Int((playback.volumeBoost * 100).rounded()) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Playback")
                .font(.system(size: 23, weight: .bold, design: .serif))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 8) {
                Text("Speed").font(.system(size: 17, design: .serif))
                HStack(spacing: 0) {
                    ForEach(PlaybackModel.availableRates, id: \.self) { rate in
                        Button {
                            playback.setRate(rate)
                        } label: {
                            Text(
                                "\(rate.formatted(.number.precision(.fractionLength(0...2))))×"
                            )
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(
                                playback.rate == rate
                                    ? NotebookStyle.highlight : .clear,
                                in: RoundedRectangle(cornerRadius: 9)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable()
                        .focused($focusedRate, equals: rate)
                        .accessibilityLabel("Speed \(rate.formatted()) times")
                        .accessibilityAddTraits(
                            playback.rate == rate ? .isSelected : []
                        )
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 10).stroke(
                        NotebookStyle.edge
                    )
                )
            }
            VStack(spacing: 8) {
                HStack {
                    Text("Volume boost").font(.system(size: 17, design: .serif))
                    Spacer()
                    Text("\(percentage)%").monospacedDigit()
                }
                Slider(
                    value: Binding(
                        get: { playback.volumeBoost },
                        set: { playback.setVolumeBoost($0) }
                    ),
                    in: 0...2,
                    step: 0.01
                )
                .tint(.orange)
                .accessibilityLabel("Volume boost")
                .accessibilityValue("\(percentage) percent")
                HStack {
                    Text("0%")
                    Spacer()
                    Text("100%")
                    Spacer()
                    Text("200%")
                }
                .font(.caption)
                .overlay(alignment: .top) {
                    Rectangle().fill(NotebookStyle.edge).frame(
                        width: 1,
                        height: 5
                    ).offset(y: -6)
                }
                .accessibilityHidden(true)
            }
            HStack {
                Spacer()
                Button("Reset") { playback.resetPlaybackSettings() }
                    .buttonStyle(.plain)
                    .padding(.vertical, 4)
                    .foregroundStyle(Color(red: 0.72, green: 0.32, blue: 0.03))
                    .accessibilityLabel("Reset speed and volume")
            }
        }
        .font(.system(size: 16))
        .foregroundStyle(NotebookStyle.ink)
        .padding(20)
        .frame(width: 320)
        .defaultFocus($focusedRate, playback.rate)
        .background(NotebookStyle.paper)
        .preferredColorScheme(.light)
    }
}

private struct PlaybackSettingsButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(NotebookStyle.ink)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(
                NotebookStyle.highlight.opacity(
                    configuration.isPressed ? 0.7 : 0.35
                ),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10).stroke(NotebookStyle.edge)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}
