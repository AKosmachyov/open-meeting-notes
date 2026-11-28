import Foundation
import Observation

@MainActor @Observable
final class HistoryModel {
    enum TranscriptEditResult { case saved, stale, failed }
    enum SpeakerEditResult { case saved(UUID), stale, failed }
    enum DeletionResult: Equatable { case deleted, activeRecording, sharedAudio, incomplete, busy }
    enum RetryResult { case started, unavailable, assetsMissing, unsupportedLanguage, restrictionUnavailable, checkpointIncompatible, failed }
    enum State {
        case loading
        case loaded([Meeting])
        case failed
    }

    let savedPeople: SavedPeopleActions?
    private let makePlayback: (() -> PlaybackModel)?
    private let makeMeetingLanguages: ((Meeting) -> MeetingLanguageModel)?
    private let loadHistory: LoadMeetingHistory
    private let revealRecording: (UUID) -> Void
    private let renameMeeting: (UUID, String) async throws -> Void
    private let deleteMeeting: (UUID) async throws -> Void
    private let finishPendingDeletions: () async throws -> Void
    private let retryProcessing: ((UUID, UUID) async throws -> Void)?
    private let installSpeechAssets: ((UUID) async throws -> Void)?
    private let loadLiveTranscript: ((Meeting) async throws -> LiveTranscriptRecord?)?
    private let editTranscript: ((UUID, UUID, TranscriptEdit) async throws -> Void)?
    private let startTranscription: ((UUID, String?) async throws -> Void)?
    private let resumeTranscription: ((UUID, UUID, String?) async throws -> Void)?
    private let cancelTranscription: ((UUID, UUID) async throws -> Void)?
    private let fileOptions: (() async throws -> [LiveModelOption])?
    private let startSpeakerProcessing: ((UUID) async throws -> Void)?
    private let cancelSpeakerProcessing: ((UUID, UUID) async throws -> Void)?
    private let correctSpeakers: ((UUID, UUID, UUID?, SpeakerCorrection) async throws -> UUID)?
    private let suggestSpeaker: ((UUID, UUID) async throws -> [SpeakerSuggestion])?
    private let enrollSpeaker: ((UUID, UUID, UUID) async throws -> Void)?
    private let removeSpeakerProfile: ((UUID, UUID) async throws -> Void)?
    private let setAudioSelection: ((UUID, UUID?, UUID, AudioRange?) async throws -> Void)?
    private let importTranscript: ((UUID, URL) async throws -> Void)?
    private let importAudio: ((URL, @escaping @Sendable (Double) async -> Void) async throws -> UUID)?
    private let exportAudio: ((UUID, Bool, UUID?, URL) async throws -> Void)?
    private let exportTranscript: ((UUID, Bool, URL) async throws -> Void)?
    private let prepareNotes: ((UUID) async throws -> NoteGenerationOptions)?
    private let startNotes: ((PreparedNoteGeneration) async throws -> Void)?
    private let cancelNotes: ((UUID, UUID) async throws -> Void)?
    private let editNote: ((UUID, UUID, NoteEdit) async throws -> UUID)?
    private let remoteProviders: (() async throws -> [ProviderConfiguration])?
    private let prepareRemote: ((UUID, UUID) async throws -> PreparedRemoteTranscription)?
    private let startRemote: ((PreparedRemoteTranscription) async throws -> Void)?
    private let chooseExportDestination: ((String, String) async -> ExportDestination?)?
    private let appleFileDefault: () -> Bool
    private(set) var deletingIDs: Set<UUID> = []
    private(set) var importingAudio = false
    private(set) var importProgress = 0.0
    private(set) var importError: String?
    private var importTask: Task<Void, Never>?
    private(set) var state: State = .loading
    private var loadGeneration = 0

    init(loadHistory: LoadMeetingHistory, makePlayback: (() -> PlaybackModel)? = nil,
         makeMeetingLanguages: ((Meeting) -> MeetingLanguageModel)? = nil, revealRecording: @escaping (UUID) -> Void = { _ in },
         renameMeeting: @escaping (UUID, String) async throws -> Void = { _, _ in throw ProcessingError.invalidTransition },
         deleteMeeting: @escaping (UUID) async throws -> Void = { _ in throw ProcessingError.invalidTransition },
         finishPendingDeletions: @escaping () async throws -> Void = { throw ProcessingError.invalidTransition },
         retryProcessing: ((UUID, UUID) async throws -> Void)? = nil,
         installSpeechAssets: ((UUID) async throws -> Void)? = nil,
         loadLiveTranscript: ((Meeting) async throws -> LiveTranscriptRecord?)? = nil,
         appleFileDefault: @escaping () -> Bool = { true },
         startTranscription: ((UUID, String?) async throws -> Void)? = nil,
         editTranscript: ((UUID, UUID, TranscriptEdit) async throws -> Void)? = nil,
         cancelTranscription: ((UUID, UUID) async throws -> Void)? = nil,
         resumeTranscription: ((UUID, UUID, String?) async throws -> Void)? = nil,
         fileOptions: (() async throws -> [LiveModelOption])? = nil,
         startSpeakerProcessing: ((UUID) async throws -> Void)? = nil,
         cancelSpeakerProcessing: ((UUID, UUID) async throws -> Void)? = nil,
         correctSpeakers: ((UUID, UUID, UUID?, SpeakerCorrection) async throws -> UUID)? = nil,
         suggestSpeaker: ((UUID, UUID) async throws -> [SpeakerSuggestion])? = nil,
         enrollSpeaker: ((UUID, UUID, UUID) async throws -> Void)? = nil,
         removeSpeakerProfile: ((UUID, UUID) async throws -> Void)? = nil,
         setAudioSelection: ((UUID, UUID?, UUID, AudioRange?) async throws -> Void)? = nil,
         importTranscript: ((UUID, URL) async throws -> Void)? = nil,
         importAudio: ((URL, @escaping @Sendable (Double) async -> Void) async throws -> UUID)? = nil,
         exportAudio: ((UUID, Bool, UUID?, URL) async throws -> Void)? = nil,
         exportTranscript: ((UUID, Bool, URL) async throws -> Void)? = nil,
         prepareNotes: ((UUID) async throws -> NoteGenerationOptions)? = nil,
         startNotes: ((PreparedNoteGeneration) async throws -> Void)? = nil,
         cancelNotes: ((UUID, UUID) async throws -> Void)? = nil,
         editNote: ((UUID, UUID, NoteEdit) async throws -> UUID)? = nil,
         remoteProviders: (() async throws -> [ProviderConfiguration])? = nil,
         prepareRemote: ((UUID, UUID) async throws -> PreparedRemoteTranscription)? = nil,
         startRemote: ((PreparedRemoteTranscription) async throws -> Void)? = nil,
         chooseExportDestination: ((String, String) async -> ExportDestination?)? = nil,
         savedPeople: SavedPeopleActions? = nil) {
        self.savedPeople = savedPeople
        self.loadHistory = loadHistory
        self.makePlayback = makePlayback
        self.makeMeetingLanguages = makeMeetingLanguages
        self.revealRecording = revealRecording
        self.renameMeeting = renameMeeting
        self.deleteMeeting = deleteMeeting
        self.finishPendingDeletions = finishPendingDeletions
        self.retryProcessing = retryProcessing
        self.installSpeechAssets = installSpeechAssets
        self.loadLiveTranscript = loadLiveTranscript
        self.appleFileDefault = appleFileDefault
        self.startTranscription = startTranscription
        self.editTranscript = editTranscript
        self.cancelTranscription = cancelTranscription
        self.resumeTranscription = resumeTranscription
        self.fileOptions = fileOptions
        self.startSpeakerProcessing = startSpeakerProcessing
        self.cancelSpeakerProcessing = cancelSpeakerProcessing
        self.correctSpeakers = correctSpeakers
        self.suggestSpeaker = suggestSpeaker; self.enrollSpeaker = enrollSpeaker; self.removeSpeakerProfile = removeSpeakerProfile
        self.setAudioSelection = setAudioSelection
        self.importTranscript = importTranscript
        self.importAudio = importAudio
        self.exportAudio = exportAudio; self.exportTranscript = exportTranscript
        self.prepareNotes = prepareNotes; self.startNotes = startNotes; self.cancelNotes = cancelNotes
        self.editNote = editNote
        self.remoteProviders = remoteProviders; self.prepareRemote = prepareRemote; self.startRemote = startRemote
        self.chooseExportDestination = chooseExportDestination
    }

    func startSpeakers(meetingID: UUID) async -> RetryResult {
        guard let startSpeakerProcessing else { return .unavailable }
        do { try await startSpeakerProcessing(meetingID); await load(silently: true); return .started }
        catch DiarizationError.assetsMissing { return .assetsMissing }
        catch { await load(silently: true); return .failed }
    }
    func cancelSpeakers(meetingID: UUID, jobID: UUID) async -> Bool {
        guard let cancelSpeakerProcessing else { return false }
        do { try await cancelSpeakerProcessing(meetingID, jobID); await load(silently: true); return true }
        catch { await load(silently: true); return false }
    }
    func correct(meetingID: UUID, diarizationID: UUID, expectedID: UUID?, correction: SpeakerCorrection) async -> SpeakerEditResult {
        guard let correctSpeakers else { return .failed }
        do { let id = try await correctSpeakers(meetingID, diarizationID, expectedID, correction); await load(silently: true); return .saved(id) }
        catch SpeakerCorrectionError.staleRevision { await load(silently: true); return .stale }
        catch { await load(silently: true); return .failed }
    }
    func suggest(meetingID: UUID, speakerID: UUID) async -> [SpeakerSuggestion]? {
        guard let suggestSpeaker else { return nil }
        return try? await suggestSpeaker(meetingID, speakerID)
    }
    func enroll(meetingID: UUID, speakerID: UUID, participantID: UUID) async -> Bool {
        guard let enrollSpeaker else { return false }
        do { try await enrollSpeaker(meetingID, speakerID, participantID); return true } catch { return false }
    }
    func removeProfile(seriesID: UUID, participantID: UUID) async -> Bool {
        guard let removeSpeakerProfile else { return false }
        do { try await removeSpeakerProfile(seriesID, participantID); return true } catch { return false }
    }
    func selectAudio(meetingID: UUID, expectedSelectionID: UUID?, audioID: UUID, range: AudioRange?) async -> Bool {
        guard let setAudioSelection else { return false }
        do { try await setAudioSelection(meetingID, expectedSelectionID, audioID, range); await load(silently: true); return true }
        catch { await load(silently: true); return false }
    }
    func importText(meetingID: UUID, url: URL) async -> Bool {
        guard let importTranscript else { return false }
        do { try await importTranscript(meetingID, url); await load(silently: true); return true }
        catch { await load(silently: true); return false }
    }
    func startAudioImport(url: URL) {
        guard !importingAudio, importAudio != nil else { return }
        importingAudio = true; importProgress = 0; importError = nil
        importTask = Task { await importRecording(url: url); importTask = nil }
    }
    func cancelAudioImport() { importTask?.cancel() }
    private func importRecording(url: URL) async {
        guard let importAudio else { importingAudio = false; return }
        do {
            _ = try await importAudio(url) { value in await MainActor.run { self.importProgress = value } }
            await load(silently: true)
        } catch {
            if error is CancellationError || (error as? AudioImportError) == .cancelled { importError = nil }
            else { switch error as? AudioImportError {
            case .unsupported: importError = "Choose PCM WAV or CAF, or unprotected AAC M4A, with one or two channels."
            case .tooLarge, .tooLong: importError = "The file exceeds the 4 GiB or eight-hour import limit."
            case .cleanupRequired: importError = "Import failed and cleanup needs attention. Open History and retry cleanup."
            case .storage: importError = "The audio could not be stored. Check available disk space."
            default: importError = "The audio could not be read or imported. The selected file was not changed."
            } }
            await load(silently: true)
        }
        importingAudio = false
    }
    func dismissImportError() { importError = nil }
    func saveAudio(meetingID: UUID, original: Bool, sourceID: UUID?, url: URL) async -> String? {
        guard let exportAudio else { return "Audio export is unavailable." }
        do { try await exportAudio(meetingID, original, sourceID, url); return nil }
        catch AudioExportError.missingAudio { return "Some audio files are missing or unreadable; no export was written." }
        catch AudioExportError.tooLarge { return "The audio exceeds the WAV size limit." }
        catch AudioExportError.signalOutOfRange { return "The audio level exceeds the WAV range; no export was written." }
        catch { return "The audio could not be exported. The original recording is unchanged." }
    }
    func saveTranscript(meetingID: UUID, timed: Bool, url: URL) async -> String? {
        guard let exportTranscript else { return "Transcript export is unavailable." }
        do { try await exportTranscript(meetingID, timed, url); return nil }
        catch TranscriptExportError.invalidTiming, TranscriptExportError.unalignedSelection { return "Some transcript timing is missing, uncertain, or crosses a trim boundary. Export plain text or correct the timing first." }
        catch { return "The transcript could not be exported. The original is unchanged." }
    }
    func prepareNoteRequest(meetingID: UUID) async throws -> NoteGenerationOptions {
        guard let prepareNotes else { throw NoteGenerationError.unavailable }
        return try await prepareNotes(meetingID)
    }
    func sendNoteRequest(_ request: PreparedNoteGeneration) async -> Bool {
        guard let startNotes else { return false }
        do { try await startNotes(request); await load(silently: true); return true } catch { await load(silently: true); return false }
    }
    func cancelNoteRequest(meetingID: UUID, jobID: UUID) async -> Bool {
        guard let cancelNotes else { return false }
        do { try await cancelNotes(meetingID, jobID); await load(silently: true); return true } catch { await load(silently: true); return false }
    }
    func saveNoteEdit(meetingID: UUID, revisionID: UUID, edit: NoteEdit) async -> UUID? {
        guard let editNote else { return nil }
        do {
            let savedID = try await editNote(meetingID, revisionID, edit)
            await load(silently: true)
            return savedID
        } catch {
            await load(silently: true)
            return nil
        }
    }
    func availableRemoteProviders() async -> [ProviderConfiguration] { (try? await remoteProviders?()) ?? [] }
    func prepareRemoteRequest(meetingID: UUID, providerID: UUID) async -> PreparedRemoteTranscription? {
        guard let prepareRemote else { return nil }; return try? await prepareRemote(meetingID, providerID)
    }
    func startRemoteRequest(_ request: PreparedRemoteTranscription) async -> Bool {
        guard let startRemote else { return false }
        do { try await startRemote(request); await load(silently: true); return true } catch { await load(silently: true); return false }
    }
    func chooseExport(title: String, ext: String) async -> ExportDestination? { await chooseExportDestination?(title, ext) }

    func retry(meetingID: UUID, jobID: UUID) async -> RetryResult {
        guard let retryProcessing else { return .unavailable }
        do { try await retryProcessing(meetingID, jobID); await load(); return .started }
        catch TranscriptionError.assetsMissing { return .assetsMissing }
        catch TranscriptionError.unsupportedLanguage { return .unsupportedLanguage }
        catch TranscriptionError.languageRestrictionUnsupported { return .restrictionUnavailable }
        catch TranscriptionError.unavailable { return .unavailable }
        catch { await load(); return .failed }
    }

    func edit(meetingID: UUID, revisionID: UUID, edit: TranscriptEdit) async -> TranscriptEditResult {
        guard let editTranscript else { return .failed }
        do { try await editTranscript(meetingID, revisionID, edit); await load(silently: true); return .saved }
        catch TranscriptEditingError.staleRevision { await load(silently: true); return .stale }
        catch { await load(silently: true); return .failed }
    }

    func availableFileModels() async throws -> [LiveModelOption] { try await fileOptions?() ?? [] }
    func start(meetingID: UUID, modelID: String?) async -> RetryResult {
        guard let startTranscription else { return .unavailable }
        do { try await startTranscription(meetingID, modelID); await load(silently: true); return .started }
        catch TranscriptionError.assetsMissing { return .assetsMissing }
        catch TranscriptionError.unsupportedLanguage { return .unsupportedLanguage }
        catch TranscriptionError.languageRestrictionUnsupported { return .restrictionUnavailable }
        catch TranscriptionError.unavailable { return .unavailable }
        catch { await load(silently: true); return .failed }
    }
    func resume(meetingID: UUID, jobID: UUID, modelID: String?) async -> RetryResult {
        guard let resumeTranscription else { return .unavailable }
        do { try await resumeTranscription(meetingID, jobID, modelID); await load(silently: true); return .started }
        catch is TranscriptionResumeError { return .checkpointIncompatible }
        catch TranscriptionError.assetsMissing { return .assetsMissing }
        catch TranscriptionError.unsupportedLanguage { return .unsupportedLanguage }
        catch TranscriptionError.languageRestrictionUnsupported { return .restrictionUnavailable }
        catch TranscriptionError.unavailable { return .unavailable }
        catch { await load(silently: true); return .failed }
    }
    func cancel(meetingID: UUID, jobID: UUID) async -> Bool {
        guard let cancelTranscription else { return false }
        do { try await cancelTranscription(meetingID, jobID); await load(silently: true); return true }
        catch { await load(silently: true); return false }
    }

    var canOfferSpeechAssets: Bool { appleFileDefault() }

    func installSpeech(meetingID: UUID) async -> Bool {
        guard let installSpeechAssets else { return false }
        do { try await installSpeechAssets(meetingID); return true }
        catch { return false }
    }

    func rename(id: UUID, title: String) async -> Bool {
        do { try await renameMeeting(id, title); await load(silently: true); return true }
        catch { return false }
    }

    func delete(id: UUID) async -> DeletionResult {
        guard deletingIDs.insert(id).inserted else { return .busy }
        defer { deletingIDs.remove(id) }
        do {
            try await deleteMeeting(id)
            // Keep the loaded view hierarchy and surviving row identities intact.
            // An older read must not restore the meeting after deletion completes.
            loadGeneration += 1
            if case .loaded(let meetings) = state {
                state = .loaded(meetings.filter { $0.id != id })
            } else {
                await load(silently: true)
            }
            return .deleted
        }
        catch MeetingDeletionError.activeRecording { return .activeRecording }
        catch MeetingDeletionError.sharedAudio { return .sharedAudio }
        catch { await load(silently: true); return .incomplete }
    }

    func retryDeletionCleanup() async -> Bool {
        do { try await finishPendingDeletions(); await load(silently: true); return true }
        catch { return false }
    }

    func playbackModel() -> PlaybackModel? { makePlayback?() }
    func meetingLanguageModel(for meeting: Meeting) -> MeetingLanguageModel? { makeMeetingLanguages?(meeting) }

    func liveTranscript(for meeting: Meeting) async throws -> LiveTranscriptRecord? {
        try await loadLiveTranscript?(meeting)
    }

    func revealFiles(for meetingID: UUID) { revealRecording(meetingID) }

    func changes() async -> AsyncStream<Void> { await loadHistory.changes() }

    func load(silently: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        if !silently { state = .loading }
        do {
            let meetings = try await loadHistory()
            guard !Task.isCancelled, generation == loadGeneration else { return }
            state = .loaded(meetings)
        } catch is CancellationError {
            return
        } catch {
            guard generation == loadGeneration else { return }
            state = .failed
        }
    }
}
