import Foundation

@MainActor
struct AppComposition {
    private let repository: LocalMeetingRepository
    private let root: URL
    private let startup: RecordingStartup
    private let deleteMeeting: DeleteMeeting
    private let jobRunner: TranscriptJobRunner
    private let diarizationRunner: DiarizationJobRunner
    private let noteRunner: NoteGenerationRunner
    private let modelAssets: ModelAssetService
    private let speakerAssets: DiarizationModelAssets
    private let identityProfiles: LocalSpeakerEnrollmentStore
    private let identityRegistry: SpeakerIdentityWorkRegistry
    private let savedVoices: SavedVoiceService
    private let seriesProfiles: SeriesProfileCoordinator
    private let providerSecrets: KeychainProviderSecrets
    private let providerStore: LocalProviderConfigurationStore

    init(root: URL? = nil) {
        let selectedRoot = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenMeetingNotes", isDirectory: true)
        self.root = selectedRoot
        let store = LocalMeetingRepository(root: selectedRoot)
        repository = store
        let runner = TranscriptJobRunner(store: store, diagnostics: ProcessingDiagnosticsLogger())
        jobRunner = runner
        let speakerRunner = DiarizationJobRunner(store: store, diagnostics: ProcessingDiagnosticsLogger())
        diarizationRunner = speakerRunner
        let notes = NoteGenerationRunner(store: store)
        noteRunner = notes
        let profiles = LocalSpeakerEnrollmentStore(root: selectedRoot)
        let identityWork = SpeakerIdentityWorkRegistry()
        identityProfiles = profiles; identityRegistry = identityWork
        seriesProfiles = SeriesProfileCoordinator(series: store, profiles: profiles, registry: identityWork)
        let secrets = KeychainProviderSecrets()
        providerSecrets = secrets
        providerStore = LocalProviderConfigurationStore(root: selectedRoot, secrets: secrets)
        let deletion = DeleteMeeting(store: store, cancelAndWait: { ids in
            await runner.cancelAfterDeletion(ids)
            await speakerRunner.cancelAfterDeletion(ids)
            await notes.cancelAfterDeletion(ids)
            guard await runner.waitUntilStopped(ids), await speakerRunner.waitUntilStopped(ids), await notes.waitUntilStopped(ids) else {
                throw DeleteMeeting.DeletionError.processingStillStopping
            }
        }, removeOwnedAudio: { id, paths in
            guard await identityWork.closeAndWait(meetingID: id) else { throw DeleteMeeting.DeletionError.processingStillStopping }
            try await profiles.removeMeeting(id: id)
            try await Task.detached { try OwnedAudioDeletion(root: selectedRoot).remove(meetingID: id, relativeFiles: paths) }.value
        })
        deleteMeeting = deletion
        let recordingStartup = RecordingStartup(root: selectedRoot, repository: store, finishPendingDeletions: {
            try await deletion.finishPending()
        })
        startup = recordingStartup
        let models = LocalModelAssetRepository(root: selectedRoot, downloader: URLSessionModelDownloader())
        let assetService = ModelAssetService(repository: models, prepareOwnership: { try await recordingStartup.prepare() })
        modelAssets = assetService
        let voiceAssets = DiarizationModelAssets(assets: assetService)
        speakerAssets = voiceAssets
        savedVoices = SavedVoiceService(repository: store, registry: identityWork, engine: {
            #if DEBUG
            if CommandLine.arguments.contains("--design-preview"), CommandLine.arguments.contains("--design-saved-voices"),
               selectedRoot.lastPathComponent == "OpenMeetingNotes-DesignPreview" {
                return CommandLine.arguments.contains("--design-voice-model-missing") ? nil : DesignVoiceEmbedding()
            }
            #endif
            guard let url = Bundle.main.url(forResource: "model-catalog", withExtension: "json"),
                  let catalog = try? LoadModelCatalog(provider: BundledModelCatalog(url: url))(),
                  let model = catalog.speakerIdentityModels?.first(where: { $0.runtime == "speech-swift-wespeaker-a57702e6" }),
                  await voiceAssets.isInstalled(model) else { return nil }
            return WeSpeakerFileEmbedding(model: model, assets: voiceAssets, repository: store)
        }, detectSpeakers: { meetingID in
            guard let url = Bundle.main.url(forResource: "model-catalog", withExtension: "json"),
                  let catalog = try? LoadModelCatalog(provider: BundledModelCatalog(url: url))(),
                  let model = catalog.diarizationModels?.first(where: { $0.runtime == "speech-swift-a57702e6" }),
                  await voiceAssets.isInstalled(model) else { return }
            let engine = Community1FileDiarizer(model: model, assets: voiceAssets, repository: store)
            _ = try? await StartStoredDiarization(repository: store, store: store, runner: speakerRunner, engine: engine,
                provenance: .init(modelID: model.id, modelVersion: model.version, runtimeVersion: model.runtime))(meetingID: meetingID)
        })
    }

    func makeCaptureSourcesModel() -> CaptureSourcesModel {
        CaptureSourcesModel(discovery: MacCaptureSourceDiscovery(), monitor: MicrophoneActivityMonitor(), processMonitor: ProcessAudioActivityMonitor())
    }

    func makeRecordingSessionModel() -> RecordingSessionModel {
        RecordingSessionModel(loadInitialLiveModels: {
            let options = try await availableLiveModels()
            let saved = try UserDefaultsTranscriptionDefaults().load().liveModelID
            return InitialLiveModelChoices(options: options, defaultModelID: options.contains { $0.modelID == saved } ? saved : nil)
        }, loadLanguageDefaults: { (try? UserDefaultsLanguagePreferences().load().identifiers) ?? [] }, makeSession: { title, microphone, application, live, seriesID, selection, languages in
            try await makeRecordingSession(title: title, microphoneDeviceID: microphone, applicationGroupID: application, liveEnabled: live, seriesID: seriesID, initialLiveSelection: selection, languageOverride: languages)
        }, onFinished: { meetingID in
            let history = makeHistoryModel()
            return await startAutomaticRecordingProcessing(models: { try await availableFileModels() },
                transcribe: { await history.start(meetingID: meetingID, modelID: $0) == .started },
                speakers: { await history.startSpeakers(meetingID: meetingID) == .started })
        })
    }

    func makeLanguagePreferencesModel() -> LanguagePreferencesModel {
        LanguagePreferencesModel(store: UserDefaultsLanguagePreferences(), assessment: languageAssessment())
    }

    func modelAssetService() -> ModelAssetService { modelAssets }

    func makeProviderSettingsModel() -> ProviderSettingsModel {
        ProviderSettingsModel(store: providerStore, secrets: providerSecrets, tester: URLSessionProviderConnectionTester(),
                              prepare: { try await startup.prepare() })
    }

    func makeSeriesModel() -> SeriesModel {
        SeriesModel(loadSeries: { try await startup.prepare(); try await seriesProfiles.recover(); return try await repository.listSeries() },
                    loadMeetings: { try await startup.prepare(); return try await repository.list() },
                    save: { value in
                        try await startup.prepare()
                        try await seriesProfiles.save(value)
                    },
                    delete: { id in
                        try await startup.prepare()
                        try await seriesProfiles.delete(id)
                    })
    }

    func recoverSeriesProfileCleanup() async {
        do { try await startup.prepare(); savedVoices.start(); try await seriesProfiles.recover() }
        catch { /* The durable cleanup remains pending and can be retried in Recurring Meetings. */ }
    }

    private func makeSpeakerIdentityService() throws -> SpeakerIdentityService {
        guard let model = try loadModelCatalog().speakerIdentityModels?.first(where: { $0.runtime == "speech-swift-wespeaker-a57702e6" }) else { throw SpeakerIdentityError.unavailable }
        return SpeakerIdentityService(meetings: repository, profiles: identityProfiles, registry: identityRegistry,
                                      engine: WeSpeakerFileEmbedding(model: model, assets: speakerAssets, repository: repository))
    }

    func loadModelCatalog() throws -> ModelCatalog {
        guard let url = Bundle.main.url(forResource: "model-catalog", withExtension: "json") else { throw CatalogError.invalidCatalog }
        return try LoadModelCatalog(provider: BundledModelCatalog(url: url))()
    }

    func makeModelLibraryModel() -> ModelLibraryModel {
        ModelLibraryModel(catalog: { try loadModelCatalog() }, assets: modelAssets,
                          store: UserDefaultsTranscriptionDefaults(), appleAssessment: {
            let languages = (try? UserDefaultsLanguagePreferences().load().identifiers) ?? []
            guard languages.count <= 1 else { return "Choose one meeting language to check availability." }
            let locale = languages.first ?? Locale.current.identifier
            let assets = AppleSpeechAssets()
            let live = await assets.inspect(localeIdentifier: locale, mode: .live)
            let file = await assets.inspect(localeIdentifier: locale, mode: .file)
            func description(_ state: AppleSpeechAssets.State) -> String {
                switch state {
                case .ready: return "ready"
                case .assetsMissing: return "assets needed"
                case .unsupportedLanguage: return "language unsupported"
                case .unavailable: return "unavailable"
                }
            }
            return "live: \(description(live)); after recording: \(description(file))"
        }, speakerAssets: speakerAssets)
    }

    private func languageAssessment() -> AssessLanguageAvailability {
        AssessLanguageAvailability { identifier in
            let assets = AppleSpeechAssets()
            let file = await assets.inspect(localeIdentifier: identifier, mode: .file)
            let live = await assets.inspect(localeIdentifier: identifier, mode: .live)
            switch (file, live) {
            case (.unavailable, _), (_, .unavailable): return .unavailable
            case (.unsupportedLanguage, _), (_, .unsupportedLanguage): return .unsupported
            case (.assetsMissing, _), (_, .assetsMissing): return .missingAssets
            case (.ready, .ready): return .ready
            }
        }
    }

    func makeDefaultTranscriptionEngines() -> DefaultTranscriptionEngines {
        DefaultTranscriptionEngines(name: "Apple Speech", file: AppleSpeechFileTranscriber(repository: repository), live: AppleSpeechLiveTranscriber())
    }

    /// Construct adapters only for models whose runtime and mode are actually
    /// supported; settings can choose each mode independently in T020.
    func makeLocalFileTranscriber(modelID: String) throws -> any FileTranscribing {
        let descriptor = try localModel(modelID, mode: .file)
        return LocalModelFileTranscriber(descriptor: descriptor, assets: modelAssets, repository: repository)
    }

    func makeLocalLiveTranscriber(modelID: String) throws -> any LiveTranscribing {
        let descriptor = try localModel(modelID, mode: .live)
        return LocalModelLiveTranscriber(descriptor: descriptor, assets: modelAssets)
    }

    private func localModel(_ modelID: String, mode: TranscriptionMode) throws -> LocalModelDescriptor {
        let catalog = try loadModelCatalog()
        let supportedModels = [
            "nemotron-3.5-asr-q8", "gigaam-v3-rnnt-q8", "gigaam-v3-e2e-ctc", "gigaam-v3-rnnt",
            "whisper-small", "whisper-large-v3-turbo"
        ]
        guard let model = catalog.models.first(where: { $0.id == modelID }),
              model.integration == .available, model.runtime == "transcribe.cpp-0.4.1",
              model.modes.contains(mode), supportedModels.contains(model.id) else {
            throw TranscriptionError.unsupportedMode
        }
        return model
    }

    private func selectedFileTranscriber() async throws -> (any FileTranscribing, Bool) {
        try await ResolveFileTranscriptionDefault(store: UserDefaultsTranscriptionDefaults(),
            loadCatalog: { try loadModelCatalog() }, loadInventory: { try await modelAssets.inventory() },
            local: { try makeLocalFileTranscriber(modelID: $0) }, apple: { makeDefaultTranscriptionEngines().file })()
    }

    private func selectedLiveModelID() async throws -> String? {
        let store = UserDefaultsTranscriptionDefaults()
        let saved = try store.load()
        guard saved.liveModelID != nil else { return nil }
        let catalog = try loadModelCatalog()
        let inventory = try await modelAssets.inventory()
        let valid = saved.reconciled(catalog: catalog, inventory: inventory)
        if valid != saved { try store.save(valid) }
        return valid.liveModelID
    }

    private func availableLiveModels() async throws -> [LiveModelOption] {
        let catalog = try loadModelCatalog()
        let inventory = try await modelAssets.inventory()
        let installed = catalog.models.filter { model in
            model.integration == .available && model.modes.contains(.live) && inventory.installed.contains {
                $0.modelID == model.id && $0.version == model.version && $0.sha256 == model.artifact.sha256
            }
        }
        return [LiveModelOption(modelID: nil, name: "Apple Speech", detail: "On-device; language availability depends on system assets.")] + installed.map {
            LiveModelOption(modelID: $0.id, name: $0.name, detail: "Languages: \($0.languages.count > 8 ? "\($0.languages.count) supported" : $0.languages.joined(separator: ", ")); language hints may not be enforced.")
        }
    }

    private func availableFileModels() async throws -> [LiveModelOption] {
        let catalog = try loadModelCatalog()
        let inventory = try await modelAssets.inventory()
        let installed = catalog.models.filter { model in
            model.integration == .available && model.modes.contains(.file) && inventory.installed.contains {
                $0.modelID == model.id && $0.version == model.version && $0.sha256 == model.artifact.sha256
            }
        }
        var options = [LiveModelOption(modelID: nil, name: "Apple Speech", detail: "On-device")] + installed.map {
            LiveModelOption(modelID: $0.id, name: $0.name, detail: "Languages: \($0.languages.count > 8 ? "\($0.languages.count) supported" : $0.languages.joined(separator: ", ")); language hints may not be enforced.")
        }
        let preferred = try UserDefaultsTranscriptionDefaults().load().fileModelID
        if let index = options.firstIndex(where: { $0.modelID == preferred }), index != 0 {
            options.insert(options.remove(at: index), at: 0)
        }
        return options
    }

    private func liveTranscriber(modelID: String?, options: TranscriptionOptions) async throws -> any LiveTranscribing {
        guard let modelID else {
            let language = try options.appleSpeechLanguage(systemLanguage: Locale.current.identifier)
            switch await AppleSpeechAssets().inspect(localeIdentifier: language, mode: .live) {
            case .ready: return makeDefaultTranscriptionEngines().live
            case .assetsMissing: throw TranscriptionError.assetsMissing
            case .unsupportedLanguage: throw TranscriptionError.unsupportedLanguage
            case .unavailable: throw TranscriptionError.unavailable
            }
        }
        let engine = try makeLocalLiveTranscriber(modelID: modelID)
        _ = try TranscriptionCapabilityCheck.evaluate(await engine.capabilities(), mode: .live, options: options)
        return engine
    }

    func makePlaybackModel() -> PlaybackModel {
        PlaybackModel(transport: MacAudioPlayback(repository: repository), loadWaveform: { plan in await AudioWaveform(repository: repository).samples(for: plan) })
    }

    func makeHistoryModel() -> HistoryModel {
        HistoryModel(loadHistory: LoadMeetingHistory(repository: repository, prepare: { try await startup.prepare() }),
                     makePlayback: { makePlaybackModel() },
                     makeMeetingLanguages: { meeting in
                         MeetingLanguageModel(meeting: meeting, store: repository, defaults: UserDefaultsLanguagePreferences(), assessment: languageAssessment(), loadMeeting: { id in
                             try await repository.list().first { $0.id == id }
                         })
                     },
                     revealRecording: { MacRecordingFileReveal(root: root).reveal(meetingID: $0) },
                     renameMeeting: { id, title in
                         try await RenameMeeting(store: repository, prepare: { try await startup.prepare() })(id: id, title: title)
                     }, deleteMeeting: { id in
                         #if DEBUG
                         // This fixture verifies keyboard activation without deleting data.
                         if CommandLine.arguments.contains("--design-preview") && CommandLine.arguments.contains("--design-delete-spy") { throw MeetingDeletionError.activeRecording }
                         #endif
                         try await startup.prepare()
                         try await deleteMeeting(meetingID: id)
                     }, finishPendingDeletions: {
                         try await startup.prepare()
                         try await deleteMeeting.finishPending()
                     }, retryProcessing: { meetingID, jobID in
                         try await startup.prepare()
                         let (engine, isLocal) = try await selectedFileTranscriber()
                         try await RetryStoredTranscription(repository: repository, store: repository, runner: jobRunner,
                             diagnostics: ProcessingDiagnosticsLogger(), transcriber: engine,
                             languageDefaults: UserDefaultsLanguagePreferences(), prepareEngine: { preferences in
                                 if isLocal {
                                     _ = try TranscriptionCapabilityCheck.evaluate(await engine.capabilities(), mode: .file,
                                         options: TranscriptionOptions(preferredLanguages: preferences.identifiers))
                                     return
                                 }
                                 switch await AppleSpeechAssets().inspect(localeIdentifier: preferences.identifiers.first ?? Locale.current.identifier) {
                                 case .ready: break
                                 case .assetsMissing: throw TranscriptionError.assetsMissing
                                 case .unsupportedLanguage: throw TranscriptionError.unsupportedLanguage
                                 case .unavailable: throw TranscriptionError.unavailable
                                 }
                             })(meetingID: meetingID, jobID: jobID)
                     }, installSpeechAssets: { meetingID in
                         guard let meeting = try await repository.list().first(where: { $0.id == meetingID }) else { throw ProcessingError.meetingNotFound }
                         let preferences = try meeting.preferredLanguages.map { try LanguagePreferences($0) } ?? UserDefaultsLanguagePreferences().load()
                         let locale = preferences.identifiers.first ?? Locale.current.identifier
                         try await AppleSpeechAssets().install(localeIdentifier: locale)
                         // Live and file presets can require different system assets.
                         // A live download failure must not prevent file transcription.
                         try? await AppleSpeechAssets().install(localeIdentifier: locale, mode: .live)
                     }, loadLiveTranscript: { meeting in
                         guard let revision = meeting.audioRevisionID, !meeting.audio.isEmpty else { return nil }
                         let sourceIDs = Set(meeting.audio.map(\.id))
                         do {
                             let live = try LiveTranscriptSidecarStore(root: root, meetingID: meeting.id, revisionID: revision,
                                                                       sourceIDs: sourceIDs, create: false)
                             let record = await live.snapshot()
                             return record.segments.isEmpty && record.gaps.isEmpty ? nil : record
                         } catch LiveTranscriptSidecarStore.StoreError.notFound { return nil }
                     }, appleFileDefault: {
                         (try? UserDefaultsTranscriptionDefaults().load().fileModelID) == nil
                     }, startTranscription: { meetingID, modelID in
                         try await startup.prepare()
                         guard let selected = try await availableFileModels().first(where: { $0.modelID == modelID }) else { throw TranscriptionError.assetsMissing }
                         let engine: any FileTranscribing = try modelID.map { try makeLocalFileTranscriber(modelID: $0) } ?? makeDefaultTranscriptionEngines().file
                         _ = try await StartStoredTranscription(repository: repository, store: repository, runner: jobRunner,
                             transcriber: engine, languageDefaults: UserDefaultsLanguagePreferences(), prepareEngine: { preferences in
                                 if modelID != nil {
                                     _ = try TranscriptionCapabilityCheck.evaluate(await engine.capabilities(), mode: .file,
                                         options: TranscriptionOptions(preferredLanguages: preferences.identifiers))
                                 } else {
                                     switch await AppleSpeechAssets().inspect(localeIdentifier: preferences.identifiers.first ?? Locale.current.identifier) {
                                     case .ready: break
                                     case .assetsMissing: throw TranscriptionError.assetsMissing
                                     case .unsupportedLanguage: throw TranscriptionError.unsupportedLanguage
                                     case .unavailable: throw TranscriptionError.unavailable
                                     }
                                 }
                             }, modelName: selected.name)(meetingID: meetingID)
                     }, editTranscript: { meetingID, revisionID, edit in
                         try await startup.prepare()
                         let meeting = try await repository.list().first { $0.id == meetingID }
                         let jobs = meeting?.noteGenerationJobs?.filter { $0.state == .queued || $0.state == .running }.map(\.id) ?? []
                         let newID = try await repository.editTranscript(meetingID: meetingID, expectedRevisionID: revisionID, edit: edit)
                         if newID != revisionID { await noteRunner.cancelAfterDeletion(jobs) }
                     }, cancelTranscription: { meetingID, jobID in
                         try await jobRunner.cancel(meetingID: meetingID, jobID: jobID)
                     }, resumeTranscription: { meetingID, jobID, modelID in
                         try await startup.prepare()
                         guard modelID == nil else { throw TranscriptionResumeError.checkpointIncompatible }
                         let engine = AppleSpeechFileTranscriber(repository: repository)
                         _ = try await ResumeStoredTranscription(repository: repository, store: repository, processingStore: repository,
                             runner: jobRunner, transcriber: engine, languageDefaults: UserDefaultsLanguagePreferences(), prepareEngine: { preferences in
                                 switch await AppleSpeechAssets().inspect(localeIdentifier: preferences.identifiers.first ?? Locale.current.identifier) {
                                 case .ready: break
                                 case .assetsMissing: throw TranscriptionError.assetsMissing
                                 case .unsupportedLanguage: throw TranscriptionError.unsupportedLanguage
                                 case .unavailable: throw TranscriptionError.unavailable
                                 }
                             })(meetingID: meetingID, jobID: jobID)
                     }, fileOptions: { try await availableFileModels() }, startSpeakerProcessing: { meetingID in
                         try await startup.prepare()
                         guard let model = try loadModelCatalog().diarizationModels?.first(where: { $0.runtime == "speech-swift-a57702e6" }) else { throw DiarizationError.unavailable }
                         let engine = Community1FileDiarizer(model: model, assets: speakerAssets, repository: repository)
                         let provenance = DiarizationProvenance(modelID: model.id, modelVersion: model.version, runtimeVersion: model.runtime)
                         _ = try await StartStoredDiarization(repository: repository, store: repository, runner: diarizationRunner, engine: engine, provenance: provenance)(meetingID: meetingID)
                     }, cancelSpeakerProcessing: { meetingID, jobID in
                         try await diarizationRunner.cancel(meetingID: meetingID, jobID: jobID)
                     }, correctSpeakers: { meetingID, diarizationID, expectedID, correction in
                         try await startup.prepare()
                         return try await repository.correctSpeakers(meetingID: meetingID, diarizationRevisionID: diarizationID, expectedRevisionID: expectedID, correction: correction)
                     }, suggestSpeaker: { meetingID, speakerID in
                         try await startup.prepare()
                         return try await makeSpeakerIdentityService().suggestions(meetingID: meetingID, speakerID: speakerID)
                     }, enrollSpeaker: { meetingID, speakerID, participantID in
                         try await startup.prepare()
                         try await makeSpeakerIdentityService().enroll(meetingID: meetingID, speakerID: speakerID, participantID: participantID)
                     }, removeSpeakerProfile: { seriesID, participantID in
                         try await startup.prepare()
                         guard await identityRegistry.closeSeriesAndWait(id: seriesID) else { throw DeleteMeeting.DeletionError.processingStillStopping }
                         do { try await identityProfiles.removeParticipant(seriesID: seriesID, participantID: participantID); await identityRegistry.reopenSeries(id: seriesID) }
                         catch { await identityRegistry.reopenSeries(id: seriesID); throw error }
                     }, setAudioSelection: { meetingID, expectedID, audioID, range in
                         try await startup.prepare()
                         let meeting = try await repository.list().first { $0.id == meetingID }
                         let jobs = (meeting?.jobs.filter { $0.state == .running || $0.state == .queued }.map(\.id) ?? []) +
                             (meeting?.diarizationJobs?.filter { $0.state == .running || $0.state == .queued }.map(\.id) ?? [])
                         _ = try await repository.setAudioSelection(meetingID: meetingID, expectedSelectionID: expectedID, expectedAudioID: audioID, range: range)
                         await jobRunner.cancelAfterDeletion(jobs); await diarizationRunner.cancelAfterDeletion(jobs)
                     }, importTranscript: { meetingID, url in
                         try await startup.prepare()
                         try await ImportTranscript(repository: repository, runner: jobRunner, noteRunner: noteRunner, files: MacTranscriptFileReader())(meetingID: meetingID, url: url)
                     }, importAudio: { url, progress in
                         try await startup.prepare()
                         return try await AudioFileImporter(root: root, repository: repository, deletion: deleteMeeting).run(url: url, progress: progress)
                     }, exportAudio: { meetingID, original, sourceID, url in
                         try await startup.prepare()
                         let token = try await identityRegistry.begin(meetingID: meetingID)
                         do {
                             guard let meeting = try await repository.list().first(where: { $0.id == meetingID }) else { throw AudioExportError.missingAudio }
                             let temporary = try await AudioExportRenderer(repository: repository).render(meeting: meeting, original: original, sourceID: sourceID) { _ in }
                             await identityRegistry.end(meetingID: meetingID, token: token)
                             defer { try? FileManager.default.removeItem(at: temporary) }
                             let publisher = Task.detached { try ExportPublisher(root: root).publish(source: temporary, destination: url) }
                             try await withTaskCancellationHandler(operation: { try await publisher.value }, onCancel: { publisher.cancel() })
                         } catch { await identityRegistry.end(meetingID: meetingID, token: token); throw error }
                     }, exportTranscript: { meetingID, timed, url in
                         try await startup.prepare()
                         guard let meeting = try await repository.list().first(where: { $0.id == meetingID }), let revision = meeting.transcriptRevisions.last else { throw TranscriptExportError.unavailable }
                         let duration = max(meeting.recordingSession?.activeDuration ?? 0, meeting.audio.flatMap(\.chunks).map(\.originalRange.end).max() ?? 0)
                         let timeline = try ActiveAudioTimeline(originalDuration: duration, activeRange: meeting.activeRange)
                         var live: LiveTranscriptRecord?
                         if !timed, let audioID = meeting.audioRevisionID, !meeting.audio.isEmpty,
                            let store = try? LiveTranscriptSidecarStore(root: root, meetingID: meeting.id, revisionID: audioID, sourceIDs: Set(meeting.audio.map(\.id)), create: false) {
                             live = await store.snapshot()
                         }
                         let data = try timed ? TranscriptExport.webVTT(meeting: meeting, revision: revision, timeline: timeline) : TranscriptExport.plain(meeting: meeting, revision: revision, live: live)
                         let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("omn-text-export-\(UUID().uuidString)")
                         defer { try? FileManager.default.removeItem(at: temporary) }
                         try data.write(to: temporary, options: .atomic)
                         let publisher = Task.detached { try ExportPublisher(root: root).publish(source: temporary, destination: url) }
                         try await withTaskCancellationHandler(operation: { try await publisher.value }, onCancel: { publisher.cancel() })
                     }, prepareNotes: { meetingID in
                         try await startup.prepare()
                         #if DEBUG
                         if DesignPreviewFixture.usesNoteFixture(root: root) {
                             try await DesignPreviewFixture.prepareNoteProviders(in: providerStore)
                         }
                         #endif
                         return try await PrepareNoteGeneration(meetings: repository, providers: providerStore)(meetingID: meetingID)
                     }, startNotes: { prepared in
                         try await startup.prepare()
                         _ = try await StartPreparedNoteGeneration(meetings: repository, providers: providerStore, secrets: providerSecrets,
                             runner: noteRunner, makeAdapter: { config, secret in
                                 #if DEBUG
                                 if DesignPreviewFixture.usesNoteFixture(root: root) {
                                     return DesignPreviewFixture.FailedNoteGeneration()
                                 }
                                 #endif
                                 switch config.kind {
                                 case .claude: return ClaudeNoteAdapter(configuration: config, secret: secret, client: SafeProviderHTTPClient())
                                 case .openAICompatible: return OpenAICompatibleNoteAdapter(configuration: config, secret: secret, client: SafeProviderHTTPClient())
                                 }
                             })(prepared)
                     }, cancelNotes: { meetingID, jobID in
                         try await noteRunner.cancel(meetingID: meetingID, jobID: jobID)
                     }, editNote: { meetingID, revisionID, edit in
                         try await startup.prepare()
                         return try await repository.editGeneratedNote(meetingID: meetingID, expectedRevisionID: revisionID, edit: edit)
                     }, remoteProviders: {
                         try await startup.prepare()
                         return try await providerStore.list().filter { (try? OpenAITranscriptionContract.endpoint($0)) != nil }
                     }, prepareRemote: { meetingID, providerID in
                         try await startup.prepare()
                         return try await PrepareRemoteTranscription(repository: repository, providers: providerStore,
                             languageDefaults: UserDefaultsLanguagePreferences(), validateProvider: { _ = try OpenAITranscriptionContract.endpoint($0) },
                             mapLanguages: { try OpenAITranscriptionContract.languageCodes($0) })(meetingID: meetingID, providerID: providerID)
                     }, startRemote: { request in
                         try await startup.prepare()
                         _ = try await StartPreparedRemoteTranscription(repository: repository, providers: providerStore, secrets: providerSecrets,
                             languageDefaults: UserDefaultsLanguagePreferences(), runner: jobRunner,
                             validateProvider: { _ = try OpenAITranscriptionContract.endpoint($0) }, mapLanguages: { try OpenAITranscriptionContract.languageCodes($0) },
                             makeEngine: { config, secret in OpenAIFileTranscriber(configuration: config, secret: secret, repository: repository, client: SafeProviderHTTPClient()) })(request)
                     }, chooseExportDestination: { title, ext in
                         await MacSaveFilePicker.choose(title: title, extension: ext)
                     }, savedPeople: SavedPeopleActions(list: {
                         try await startup.prepare()
                         return try await repository.savedPeopleLibrary().people
                     }, renameSpeaker: { id, request in
                         try await startup.prepare()
                         return try await savedVoices.rename(meetingID: id, request: request)
                     }, renamePerson: { id, name in
                         try await startup.prepare()
                         try await repository.updateSavedPerson(id: id, name: name)
                     }, forgetVoice: { id in
                         try await startup.prepare()
                         try await repository.forgetSavedVoice(personID: id)
                     }))
    }

    /// One meeting and stable source IDs are shared by all pause/resume segments.
    func makeRecordingSession(title: String, microphoneDeviceID: String,
                              applicationGroupID: String, liveEnabled: Bool = false, seriesID: UUID? = nil,
                              initialLiveSelection: InitialLiveModelSelection = .appDefault,
                              languageOverride: [String]? = nil) async throws -> RecordingSessionHandle {
        try await startup.prepare()
        let meetingID = UUID(), revisionID = UUID(), microphoneID = UUID(), applicationID = UUID()
        let sources = [AudioSource(id: microphoneID, kind: "microphone", chunks: []),
                       AudioSource(id: applicationID, kind: "application", chunks: [])]
        if let seriesID {
            try await repository.createOccurrence(seriesID: seriesID, meetingID: meetingID, audioRevisionID: revisionID, audio: sources, languageOverride: languageOverride)
        } else {
            try await repository.save(Meeting(id: meetingID, title: title, createdAt: .now,
                                              audio: sources, audioRevisionID: revisionID, preferredLanguages: try languageOverride.map { try LanguagePreferences($0).identifiers }))
        }
        try await repository.enablePostCallSpeakerDetection(meetingID: meetingID)
        var registry: LiveSessionRegistry? = LiveSessionRegistry()
        var liveConfiguration: LiveRecordingConfiguration?
        if liveEnabled {
            do {
                let meeting = try await repository.list().first { $0.id == meetingID }
                let languages = try meeting?.preferredLanguages ?? UserDefaultsLanguagePreferences().load().identifiers
                let options = TranscriptionOptions(preferredLanguages: languages)
                let initialID: String?
                switch initialLiveSelection {
                case .appDefault: initialID = try await selectedLiveModelID()
                case .model(let id): initialID = id
                }
                let initial = DeferredLiveTranscriber(resolve: { try await liveTranscriber(modelID: initialID, options: options) })
                let liveRegistry = LiveSessionRegistry(initialID: initialID, initial: initial,
                    resolve: { id in try await liveTranscriber(modelID: id, options: options) },
                    loadOptions: { try await availableLiveModels() })
                registry = liveRegistry
                let store = try LiveTranscriptSidecarStore(root: root, meetingID: meetingID, revisionID: revisionID,
                                                          sourceIDs: [microphoneID, applicationID])
                liveConfiguration = LiveRecordingConfiguration(store: store, registry: liveRegistry,
                    transcriber: initial, options: options)
            } catch {
                // Live setup is optional and must never prevent capture.
                let failed = registry ?? LiveSessionRegistry()
                registry = failed
                await failed.markStorageUnavailable()
            }
        }
        let speakerModel = (try? loadModelCatalog())?.diarizationModels?.first(where: { $0.runtime == "speech-swift-a57702e6" })
        let makeSpeakerAnalyzer: (@MainActor @Sendable () -> any LiveSpeakerAnalyzing)?
        if let model = speakerModel {
            let assets = speakerAssets
            makeSpeakerAnalyzer = { @MainActor @Sendable in Community1LiveSpeakerAnalyzer(model: model, assets: assets) }
        } else { makeSpeakerAnalyzer = { @MainActor @Sendable in UnavailableLiveSpeakerAnalyzer() } }
        let sourceSelection = RecordingSourceSelection(microphone: microphoneDeviceID, application: applicationGroupID)
        let factory = MacRecordingSegmentFactory(root: root, repository: repository, meetingID: meetingID,
            revisionID: revisionID, microphoneID: microphoneID, applicationID: applicationID,
            microphoneDeviceID: microphoneDeviceID, resolveApplication: {
                let applicationGroupID = await sourceSelection.get().application
                if applicationGroupID == RecordingSessionModel.allSystemAudio { return nil }
                return try await MainActor.run {
                    let sources = try MacCaptureSourceDiscovery().applications()
                    guard let source = sources.first(where: { $0.id == applicationGroupID }) else {
                        throw MacRecordingSegmentFactory.FactoryError.sourceUnavailable
                    }
                    return source.processObjectIDs
                }
            }, clock: MacRecordingClock(), live: liveConfiguration, makeSpeakerAnalyzer: makeSpeakerAnalyzer, speakerRegistry: registry, sourceSelection: sourceSelection,
            echoCancellation: UserDefaults.standard.object(forKey: "microphoneEchoCancellation") as? Bool ?? true)
        return RecordingSessionHandle(meetingID: meetingID, microphoneID: microphoneID, applicationID: applicationID,
                                      coordinator: RecordingSessionCoordinator(factory: factory,
                                          journal: MeetingRecordingSessionJournal(repository: repository,
                                                                                 meetingID: meetingID, revisionID: revisionID)), live: registry, sources: sourceSelection)
    }

    /// Creates durable metadata before capture starts. The caller owns the
    /// pipeline and must stop it, and may consume each independent stream.
    func makeRecording(title: String, microphoneDeviceID: String,
                       processObjectIDs: [UInt32]) async throws -> RecordingComponents {
        try await startup.prepare()
        let meetingID = UUID()
        let revisionID = UUID()
        let microphoneID = UUID()
        let applicationID = UUID()
        let meeting = Meeting(id: meetingID, title: title, createdAt: Date(), audioRevisionID: revisionID)
        try await repository.save(meeting)
        let clock = MacRecordingClock()
        let timeline = RecordingHostTimeline()
        let microphoneWriter = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
                                                     sourceID: microphoneID, sourceKind: "microphone", committer: repository)
        let applicationWriter = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
                                                      sourceID: applicationID, sourceKind: "application", committer: repository)
        let microphoneIngress = RecordingWriterIngress(writer: microphoneWriter, sourceID: microphoneID, capacity: 32)
        let applicationIngress = RecordingWriterIngress(writer: applicationWriter, sourceID: applicationID, capacity: 32, cutoffOnSourceFailure: true)
        let microphoneConsumer = AudioConsumerHandoff(capacity: 32)
        let applicationConsumer = AudioConsumerHandoff(capacity: 32)
        let microphone = MicrophoneRecordingCapture(sourceID: microphoneID, timeline: timeline,
            router: RecordingAudioRouter(writer: microphoneIngress, consumer: microphoneConsumer))
        let application = ProcessAudioRecordingCapture(sourceID: applicationID, timeline: timeline,
            router: RecordingAudioRouter(writer: applicationIngress, consumer: applicationConsumer))
        let pipeline = RecordingPipeline(timeline: timeline, clock: clock,
            microphone: RecordingTrack(sourceID: microphoneID,
                source: MicrophoneTrackSource(capture: microphone, deviceID: microphoneDeviceID), ingress: microphoneIngress, consumer: microphoneConsumer),
            applicationAudio: RecordingTrack(sourceID: applicationID,
                source: ApplicationAudioTrackSource(capture: application, processObjectIDs: processObjectIDs), ingress: applicationIngress, consumer: applicationConsumer))
        return RecordingComponents(meetingID: meetingID, microphoneSourceID: microphoneID,
                                   applicationSourceID: applicationID, pipeline: pipeline,
                                   microphoneConsumer: microphoneConsumer, applicationConsumer: applicationConsumer)
    }

}


struct RecordingComponents {
    let meetingID: UUID
    let microphoneSourceID: UUID
    let applicationSourceID: UUID
    let pipeline: RecordingPipeline
    let microphoneConsumer: AudioConsumerHandoff
    let applicationConsumer: AudioConsumerHandoff
}
