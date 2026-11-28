import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
    let model: HistoryModel
    var activeRecordingID: UUID? = nil
    var liveStatus: LiveSessionStatus? = nil
    var startingProcessingIDs: Set<UUID> = []
    var automaticProcessingResults: [UUID: AutomaticRecordingProcessingResult] = [:]
    @State private var searchText = ""
    @State private var renameTarget: Meeting?
    @State private var showingRename = false
    @State private var renameTitle = ""
    @State private var renameFailed = false
    @State private var deleteTarget: Meeting?
    @State private var showingDelete = false
    @State private var deletionFailure: HistoryModel.DeletionResult?
    @State private var retryMessage: String?
    @State private var offerSpeechInstall = false
    @State private var retryInstallMeetingID: UUID?
    @State private var installingSpeech = false
    @State private var showingAudioImport = false

    private var filteredState: HistoryModel.State {
        guard case .loaded(let meetings) = model.state else { return model.state }
        return .loaded(MeetingHistoryQuery(text: searchText).apply(to: meetings))
    }

    var body: some View {
        HistoryContent(state: filteredState, savedPeople: model.savedPeople, activeRecordingID: activeRecordingID, liveStatus: liveStatus, startingProcessingIDs: startingProcessingIDs, automaticProcessingResults: automaticProcessingResults, makePlayback: { model.playbackModel() }, makeMeetingLanguages: { model.meetingLanguageModel(for: $0) }, loadLive: { try await model.liveTranscript(for: $0) },
                       fileOptions: { try await model.availableFileModels() },
                       startTranscription: { id, modelID in await model.start(meetingID: id, modelID: modelID) },
                       installSpeech: { await model.installSpeech(meetingID: $0) },
                       editTranscript: { id, revisionID, edit in await model.edit(meetingID: id, revisionID: revisionID, edit: edit) },
                       saveTitle: { await model.rename(id: $0, title: $1) },
                       cancelTranscription: { id, jobID in await model.cancel(meetingID: id, jobID: jobID) },
                       startSpeakers: { await model.startSpeakers(meetingID: $0) },
                       cancelSpeakers: { await model.cancelSpeakers(meetingID: $0, jobID: $1) },
                       correctSpeakers: { await model.correct(meetingID: $0, diarizationID: $1, expectedID: $2, correction: $3) },
                       suggestSpeaker: { await model.suggest(meetingID: $0, speakerID: $1) },
                       enrollSpeaker: { await model.enroll(meetingID: $0, speakerID: $1, participantID: $2) },
                       removeSpeakerProfile: { await model.removeProfile(seriesID: $0, participantID: $1) },
                       setAudioSelection: { await model.selectAudio(meetingID: $0, expectedSelectionID: $1, audioID: $2, range: $3) },
                       importTranscript: { await model.importText(meetingID: $0, url: $1) },
                       exportAudio: { await model.saveAudio(meetingID: $0, original: $1, sourceID: $2, url: $3) },
                       exportTranscript: { await model.saveTranscript(meetingID: $0, timed: $1, url: $2) },
                       prepareNotes: { try await model.prepareNoteRequest(meetingID: $0) },
                       startNotes: { await model.sendNoteRequest($0) },
                       cancelNotes: { await model.cancelNoteRequest(meetingID: $0, jobID: $1) },
                       editNote: { await model.saveNoteEdit(meetingID: $0, revisionID: $1, edit: $2) },
                       remoteProviders: { await model.availableRemoteProviders() },
                       prepareRemote: { await model.prepareRemoteRequest(meetingID: $0, providerID: $1) },
                       startRemote: { await model.startRemoteRequest($0) },
                       chooseExportDestination: { await model.chooseExport(title: $0, ext: $1) },
                       resumeTranscription: { id, jobID, modelID in await model.resume(meetingID: id, jobID: jobID, modelID: modelID) }, retry: {
            Task { await model.load() }
        }, revealRecording: { model.revealFiles(for: $0) }, renameMeeting: { meeting in
            renameTitle = meeting.title
            renameTarget = meeting
            showingRename = true
        }, deleteMeeting: { deleteTarget = $0; showingDelete = true }, retryProcessing: { meetingID, jobID in
            Task {
                offerSpeechInstall = false
                switch await model.retry(meetingID: meetingID, jobID: jobID) {
                case .started: break
                case .unavailable: retryMessage = "A transcription engine is not configured yet. The original recording remains available."
                case .assetsMissing:
                    offerSpeechInstall = model.canOfferSpeechAssets
                    retryInstallMeetingID = offerSpeechInstall ? meetingID : nil
                    retryMessage = offerSpeechInstall
                        ? "Apple Speech language assets are missing. Download them, then retry processing. The original recording remains available."
                        : "The selected local model is missing or unavailable. Check Models in Settings, then retry. The original recording remains available."
                case .unsupportedLanguage: retryMessage = "The selected transcription engine does not support this language. The original recording remains available."
                case .restrictionUnavailable: retryMessage = "The selected transcription engine cannot use these language settings. Choose one language or use the system language before retrying."
                case .checkpointIncompatible: retryMessage = "The saved checkpoint is incompatible. Restart transcription from the beginning."
                case .failed: retryMessage = "The processing attempt could not be started. The original recording remains available."
                }
            }
        }, deletingIDs: model.deletingIDs, isFiltered: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, searchText: $searchText, importAudio: { showingAudioImport = true }, importProgress: model.importingAudio ? model.importProgress : nil, cancelImport: { model.cancelAudioImport() })
        .fileImporter(isPresented: $showingAudioImport, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { model.startAudioImport(url: url) }
        }
        .alert("Audio import", isPresented: Binding(get: { model.importError != nil }, set: { if !$0 { model.dismissImportError() } })) {
            Button("OK") { model.dismissImportError() }
        } message: { Text(model.importError ?? "") }
        .alert("Delete meeting?", isPresented: $showingDelete) {
            Button("Delete Meeting", role: .destructive) {
                guard let id = deleteTarget?.id else { return }
                deleteTarget = nil
                Task {
                    let result = await model.delete(id: id)
                    if result != .deleted && result != .busy { deletionFailure = result }
                }
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("Delete \(deleteTarget?.title ?? "this meeting") and its app-owned audio and results? This cannot be undone. Exported files are not deleted.")
        }
        .alert("Could not delete meeting", isPresented: Binding(get: { deletionFailure != nil }, set: { if !$0 { deletionFailure = nil } })) {
            if deletionFailure == .incomplete {
                Button("Retry Cleanup") {
                    deletionFailure = nil
                    Task { if !(await model.retryDeletionCleanup()) { deletionFailure = .incomplete } }
                }
            }
            Button("OK", role: .cancel) { deletionFailure = nil }
        } message: {
            switch deletionFailure {
            case .activeRecording: Text("Stop and save the recording before deleting this meeting.")
            case .sharedAudio: Text("Another meeting references this audio. Resolve the shared reference before deleting.")
            case .incomplete: Text("Deletion is not finished. Retry cleanup or restart the app after checking storage access.")
            default: Text("Try again.")
            }
        }
        .alert("Rename meeting", isPresented: $showingRename) {
            TextField("Meeting title", text: $renameTitle)
            Button("Cancel", role: .cancel) { renameTarget = nil }
            Button("Save") {
                guard let id = renameTarget?.id else { return }
                let title = renameTitle
                renameTarget = nil
                Task { if !(await model.rename(id: id, title: title)) { renameFailed = true } }
            }
        } message: { Text("Enter a title of up to 200 characters.") }
        .alert("Could not rename meeting", isPresented: $renameFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Check the title and storage access, then try again.") }
        .alert("Processing unavailable", isPresented: Binding(get: { retryMessage != nil }, set: { if !$0 { retryMessage = nil } })) {
            if offerSpeechInstall {
                Button("Download Language Assets") {
                    offerSpeechInstall = false
                    retryMessage = nil
                    guard let meetingID = retryInstallMeetingID else { return }
                    retryInstallMeetingID = nil
                    Task {
                        installingSpeech = true
                        if !(await model.installSpeech(meetingID: meetingID)) { retryMessage = "Language assets could not be installed. Check availability and try again." }
                        installingSpeech = false
                    }
                }
            }
            Button("OK", role: .cancel) { retryMessage = nil; offerSpeechInstall = false; retryInstallMeetingID = nil }
        } message: { Text(retryMessage ?? "") }
        .overlay { if installingSpeech { ProgressView("Downloading Apple Speech language assets…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)) } }
        .task {
            // Subscribe before loading so a commit during the initial read is not missed.
            let changes = await model.changes()
            await model.load()
            #if DEBUG
            if CommandLine.arguments.contains("--design-preview") && CommandLine.arguments.contains("--design-delete-spy"), case .loaded(let meetings) = model.state, let first = meetings.first {
                deleteTarget = first
                showingDelete = true
            }
            #endif
            for await _ in changes {
                // Bound the refresh rate during frequent processing updates. The stream
                // retains the latest pending change while a refresh is underway.
                do { try await Task.sleep(for: .milliseconds(250)) } catch { break }
                await model.load(silently: true)
            }
        }
        .task {
            // Another process cannot publish to this repository actor.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
                await model.load(silently: true)
            }
        }
    }
}

struct HistoryContent: View {
    let state: HistoryModel.State
    var savedPeople: SavedPeopleActions? = nil
    var activeRecordingID: UUID? = nil
    var liveStatus: LiveSessionStatus? = nil
    var startingProcessingIDs: Set<UUID> = []
    var automaticProcessingResults: [UUID: AutomaticRecordingProcessingResult] = [:]
    var makePlayback: () -> PlaybackModel? = { nil }
    var makeMeetingLanguages: (Meeting) -> MeetingLanguageModel? = { _ in nil }
    var loadLive: (Meeting) async throws -> LiveTranscriptRecord? = { _ in nil }
    var fileOptions: () async throws -> [LiveModelOption] = { [] }
    var startTranscription: (UUID, String?) async -> HistoryModel.RetryResult = { _, _ in .unavailable }
    var installSpeech: (UUID) async -> Bool = { _ in false }
    var editTranscript: (UUID, UUID, TranscriptEdit) async -> HistoryModel.TranscriptEditResult = { _, _, _ in .failed }
    var saveTitle: (UUID, String) async -> Bool = { _, _ in false }
    var cancelTranscription: (UUID, UUID) async -> Bool = { _, _ in false }
    var startSpeakers: (UUID) async -> HistoryModel.RetryResult = { _ in .unavailable }
    var cancelSpeakers: (UUID, UUID) async -> Bool = { _, _ in false }
    var correctSpeakers: (UUID, UUID, UUID?, SpeakerCorrection) async -> HistoryModel.SpeakerEditResult = { _, _, _, _ in .failed }
    var suggestSpeaker: (UUID, UUID) async -> [SpeakerSuggestion]? = { _, _ in nil }
    var enrollSpeaker: (UUID, UUID, UUID) async -> Bool = { _, _, _ in false }
    var removeSpeakerProfile: (UUID, UUID) async -> Bool = { _, _ in false }
    var setAudioSelection: (UUID, UUID?, UUID, AudioRange?) async -> Bool = { _, _, _, _ in false }
    var importTranscript: (UUID, URL) async -> Bool = { _, _ in false }
    var exportAudio: (UUID, Bool, UUID?, URL) async -> String? = { _, _, _, _ in "Audio export is unavailable." }
    var exportTranscript: (UUID, Bool, URL) async -> String? = { _, _, _ in "Transcript export is unavailable." }
    var prepareNotes: (UUID) async throws -> NoteGenerationOptions = { _ in throw NoteGenerationError.unavailable }
    var startNotes: (PreparedNoteGeneration) async -> Bool = { _ in false }
    var cancelNotes: (UUID, UUID) async -> Bool = { _, _ in false }
    var editNote: (UUID, UUID, NoteEdit) async -> UUID? = { _, _, _ in nil }
    var remoteProviders: () async -> [ProviderConfiguration] = { [] }
    var prepareRemote: (UUID, UUID) async -> PreparedRemoteTranscription? = { _, _ in nil }
    var startRemote: (PreparedRemoteTranscription) async -> Bool = { _ in false }
    var chooseExportDestination: (String, String) async -> ExportDestination? = { _, _ in nil }
    var resumeTranscription: (UUID, UUID, String?) async -> HistoryModel.RetryResult = { _, _, _ in .unavailable }
    let retry: () -> Void
    var revealRecording: (UUID) -> Void = { _ in }
    var renameMeeting: (Meeting) -> Void = { _ in }
    var deleteMeeting: (Meeting) -> Void = { _ in }
    var retryProcessing: (UUID, UUID) -> Void = { _, _ in }
    var deletingIDs: Set<UUID> = []
    var isFiltered = false
    @Binding var searchText: String
    var importAudio: () -> Void
    var importProgress: Double? = nil
    var cancelImport: () -> Void = {}
    @State private var selectedMeetingID: UUID?
    @Environment(\.openWindow) private var openWindow

    private var meetings: [Meeting] {
        if case .loaded(let items) = state { return items }
        return []
    }
    private var monthGroups: [(month: Date, meetings: [Meeting])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: meetings) {
            calendar.date(from: calendar.dateComponents([.year, .month], from: $0.createdAt)) ?? $0.createdAt
        }
        return grouped.keys.sorted(by: >).map { (month: $0, meetings: grouped[$0]!) }
    }

    var body: some View {
        GeometryReader { geometry in
            let scale = min(max(geometry.size.width / 1250, 0.85), 1.15)
            // The notebook slice starts at 26.4% of the 1024-point artwork.
            // Its bottom 56 points contain curled pages and the leather cover;
            // reserve that same proportion as the notebook stretches vertically.
            let bottomInset = geometry.size.height * 56 / (1024 * 0.736) + 8 * scale
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Text("Recent Recordings").font(.system(size: geometry.size.width < 1100 ? 21 : 25, weight: .bold, design: .serif)).lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
                        Spacer(minLength: 2)
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass")
                            TextField("Search recordings", text: $searchText).notebookInput()
                        }.font(.system(size: 12))
                            .frame(width: max(100, min(160, geometry.size.width * 0.13)))
                    }.padding(.bottom, 16)
                    Rectangle().fill(NotebookStyle.edge.opacity(0.4)).frame(height: 1)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(monthGroups, id: \.month) { group in
                                Text(group.month.formatted(.dateTime.month(.wide).year()).uppercased())
                                    .font(.system(size: 12, weight: .semibold)).tracking(1.2).padding(.top, 17).padding(.bottom, 9)
                                ForEach(group.meetings) { meeting in
                                    meetingRow(meeting)
                                }
                            }
                            if meetings.isEmpty {
                                Text(isFiltered ? "No matching recordings" : "No recordings yet")
                                    .foregroundStyle(.secondary).padding(.top, 24)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    if let importProgress {
                        HStack {
                            ProgressView(value: importProgress).accessibilityLabel("Importing audio")
                            Button("Cancel", action: cancelImport)
                        }.padding(.top, 8)
                    }
                    HStack(spacing: 12) {
                        Button { openWindow(id: "settings") } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                        .buttonStyle(NotebookTextButtonStyle())
                        .help("App settings")
                        .accessibilityLabel("App settings")
                        Spacer()
                        Menu {
                            Button("Import Audio…", action: importAudio).disabled(importProgress != nil)
                        } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                            .help("Recording library actions")
                    }
                    .overlay {
                        Text("\(meetings.count) recordings")
                            .font(.system(size: 12)).foregroundStyle(NotebookStyle.ink.opacity(0.75))
                            .allowsHitTesting(false)
                    }
                    .font(.system(size: 14, weight: .medium)).padding(.top, 8)
                }
                .padding(.leading, 42 * scale).padding(.trailing, 24 * scale).padding(.top, 28 * scale)
                .frame(width: geometry.size.width * 0.37)
                Spacer().frame(width: 18)
                Group {
                    switch state {
                    case .loading: LoadingStateView(title: "Loading meetings")
                    case .failed: ErrorStateView(title: "History unavailable", message: "Close any other copy of Open Meeting Notes and check storage access, then try again.", retry: retry)
                    case .loaded:
                        if let meeting = meetings.first(where: { $0.id == selectedMeetingID }) ?? meetings.first {
                            MeetingDetailView(meeting: meeting, savedPeople: savedPeople, pageInsetScale: scale, liveStatus: meeting.id == activeRecordingID ? liveStatus : nil, startingProcessing: startingProcessingIDs.contains(meeting.id), automaticProcessingResult: automaticProcessingResults[meeting.id], playback: makePlayback(), languages: makeMeetingLanguages(meeting), loadLive: { try await loadLive(meeting) }, fileOptions: fileOptions, startTranscription: { await startTranscription(meeting.id, $0) }, installSpeech: { await installSpeech(meeting.id) }, editTranscript: { await editTranscript(meeting.id, $0, $1) }, saveTitle: { await saveTitle(meeting.id, $0) }, cancelTranscription: { await cancelTranscription(meeting.id, $0) }, startSpeakers: { await startSpeakers(meeting.id) }, cancelSpeakers: { await cancelSpeakers(meeting.id, $0) }, correctSpeakers: { await correctSpeakers(meeting.id, $0, $1, $2) }, suggestSpeaker: { await suggestSpeaker(meeting.id, $0) }, enrollSpeaker: { await enrollSpeaker(meeting.id, $0, $1) }, removeSpeakerProfile: { await removeSpeakerProfile($0, $1) }, setAudioSelection: { await setAudioSelection(meeting.id, $0, $1, $2) }, importTranscript: { await importTranscript(meeting.id, $0) }, exportAudio: { await exportAudio(meeting.id, $0, $1, $2) }, exportTranscript: { await exportTranscript(meeting.id, $0, $1) }, prepareNotes: { try await prepareNotes(meeting.id) }, startNotes: startNotes, cancelNotes: { await cancelNotes(meeting.id, $0) }, editNote: { await editNote(meeting.id, $0, $1) }, remoteProviders: remoteProviders, prepareRemote: { await prepareRemote(meeting.id, $0) }, startRemote: startRemote, chooseExportDestination: chooseExportDestination, resumeTranscription: { await resumeTranscription(meeting.id, $0, $1) }, revealFiles: { revealRecording(meeting.id) })
                                .id(meeting.id)
                        } else {
                            EmptyStateView(title: isFiltered ? "No matching meetings" : "No meeting selected", systemImage: "waveform", message: isFiltered ? "Try another title." : "Select a recording to see its transcript and notes.")
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.bottom, bottomInset)
        }
        .onAppear { if selectedMeetingID == nil { selectedMeetingID = activeRecordingID ?? meetings.first?.id } }
        .onChange(of: activeRecordingID) { _, id in
            if let id { selectedMeetingID = id }
        }
        .onChange(of: meetings.map(\.id)) { _, ids in
            if selectedMeetingID == nil || !ids.contains(selectedMeetingID!) { selectedMeetingID = ids.first }
        }
    }

    private func meetingRow(_ meeting: Meeting) -> some View {
        let selected = meeting.id == (selectedMeetingID ?? meetings.first?.id)
        return Button { selectedMeetingID = meeting.id } label: {
            HStack(spacing: 10) {
                Image(systemName: "mic").font(.system(size: 18)).frame(width: 38, height: 38)
                    .background(NotebookStyle.paper, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(NotebookStyle.edge.opacity(0.55)))
                VStack(alignment: .leading, spacing: 4) {
                    Text(meeting.title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                        .foregroundStyle(NotebookStyle.ink)
                    HStack(spacing: 6) {
                        Text(meeting.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                    }.font(.system(size: 12)).foregroundStyle(NotebookStyle.ink.opacity(0.7)).lineLimit(1)
                }
                Spacer(minLength: 4)
                if let duration = meeting.recordingSession?.activeDuration {
                    Text(Self.duration(duration)).font(.system(size: 12)).monospacedDigit()
                        .foregroundStyle(NotebookStyle.ink.opacity(0.8))
                }
                if startingProcessingIDs.contains(meeting.id) || meeting.jobs.contains(where: { $0.state == .queued || $0.state == .running }) {
                    ProgressView().controlSize(.small).help("Background processing is starting or running")
                }
            }.padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                .background(selected ? NotebookStyle.highlight : .clear, in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("Rename…") { renameMeeting(meeting) }
            Button("Show in Finder") { revealRecording(meeting.id) }
            if let job = meeting.jobs.last, job.state == .failed || job.state == .cancelled { Button("Restart Processing") { retryProcessing(meeting.id, job.id) } }
            Button("Delete…", role: .destructive) { deleteMeeting(meeting) }.disabled(deletingIDs.contains(meeting.id))
        }
        .overlay(alignment: .bottom) { Rectangle().fill(NotebookStyle.edge.opacity(0.25)).frame(height: 0.5) }
    }
    private static func duration(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let seconds = Int(min(max(0, value), 3_153_600_000))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

}

#Preview("Populated history") {
    NavigationStack {
        HistoryContent(state: .loaded([Meeting(id: UUID(), title: "Design review", createdAt: .now)]), retry: {}, searchText: .constant(""), importAudio: {})
    }
}
#Preview("Loading history") { HistoryContent(state: .loading, retry: {}, searchText: .constant(""), importAudio: {}) }
#Preview("History error") { HistoryContent(state: .failed, retry: {}, searchText: .constant(""), importAudio: {}) }
#Preview("Empty history") { HistoryContent(state: .loaded([]), retry: {}, searchText: .constant(""), importAudio: {}) }
