import Foundation
import Observation

@MainActor protocol ModelLibraryAssets {
    func inventory() async throws -> ModelInventory
    func install(
        _ descriptor: LocalModelDescriptor,
        progress: @escaping @Sendable (Int64, Int64) async -> Void
    ) async throws
    func remove(modelID: String) async throws
}
extension ModelAssetService: ModelLibraryAssets {}

@MainActor @Observable final class ModelLibraryModel {
    enum Operation: Equatable {
        case download(String)
        case remove(String)
    }
    private let catalogLoader: @MainActor () throws -> ModelCatalog
    private let assets: any ModelLibraryAssets
    private let speakerAssets: DiarizationModelAssets?
    private let store: any TranscriptionDefaultsStore
    private let appleAssessment: @MainActor () async -> String
    private enum DownloadItem {
        case transcription(LocalModelDescriptor)
        case speaker(DiarizationModelDescriptor)
        var id: String {
            switch self {
            case .transcription(let m): m.id
            case .speaker(let m): m.id
            }
        }
    }
    private var downloadQueue: [DownloadItem] = []
    private var operationTask: Task<Void, Never>?
    private var operationID: UUID?
    private var refreshGeneration = 0
    private var appleGeneration = 0
    private(set) var catalog: ModelCatalog?
    private(set) var inventory: ModelInventory?
    private(set) var defaults: TranscriptionDefaults = .appleSpeech
    private(set) var operation: Operation?
    private(set) var progress: Double?
    private(set) var error: String?
    private(set) var notice: String?
    private(set) var appleStatus = "Checking availability…"
    private(set) var loaded = false

    init(
        catalog: @escaping @MainActor () throws -> ModelCatalog,
        assets: any ModelLibraryAssets,
        store: any TranscriptionDefaultsStore,
        appleAssessment: @escaping @MainActor () async -> String,
        speakerAssets: DiarizationModelAssets? = nil
    ) {
        catalogLoader = catalog
        self.assets = assets
        self.store = store
        self.appleAssessment = appleAssessment
        self.speakerAssets = speakerAssets
    }
    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        loaded = false
        do {
            let catalog = try catalogLoader()
            let inventory = try await assets.inventory()
            guard generation == refreshGeneration else { return }
            let saved = try store.load()
            let valid = saved.reconciled(catalog: catalog, inventory: inventory)
            if saved != valid {
                try store.save(valid)
                notice = "An unavailable model was replaced with Apple Speech."
            }
            self.catalog = catalog
            self.inventory = inventory
            defaults = valid
            error = nil
            loaded = true
        } catch {
            guard generation == refreshGeneration else { return }
            // Do not replace saved selections when inventory or preferences
            // cannot be read: absence of evidence is not model removal.
            self.error = "Model settings could not be loaded. Try again."
            loaded = false
        }
        await refreshAppleAvailability()
    }
    func refreshAppleAvailability() async {
        appleGeneration += 1
        let generation = appleGeneration
        let status = await appleAssessment()
        if generation == appleGeneration { appleStatus = status }
    }
    func isInstalled(_ model: LocalModelDescriptor) -> Bool {
        inventory?.installed.contains {
            $0.modelID == model.id && $0.version == model.version
                && $0.sha256 == model.artifact.sha256
        } == true
    }
    func hasOlderVersion(_ model: LocalModelDescriptor) -> Bool {
        inventory?.installed.contains { $0.modelID == model.id } == true
            && !isInstalled(model)
    }
    func isInstalled(_ model: DiarizationModelDescriptor) -> Bool {
        model.components.allSatisfy { component in
            let descriptor = model.componentDescriptor(component)
            return inventory?.installed.contains {
                $0.modelID == descriptor.id && $0.version == descriptor.version
                    && $0.sha256 == descriptor.artifact.sha256
                    && $0.sizeBytes == descriptor.artifact.sizeBytes
            } == true
        }
    }
    func hasAnyComponent(_ model: DiarizationModelDescriptor) -> Bool {
        model.components.contains { component in
            inventory?.installed.contains {
                $0.modelID == model.componentDescriptor(component).id
            } == true
        }
    }
    func download(_ model: DiarizationModelDescriptor) {
        guard speakerAssets != nil, loaded, !isQueued(model.id),
            operation != .download(model.id)
        else { return }
        downloadQueue.append(.speaker(model))
        startNextDownload()
    }
    func downloadSpeakerModels() {
        guard let catalog, loaded else { return }
        for model in (catalog.diarizationModels ?? [])
            + (catalog.speakerIdentityModels ?? []) where !isInstalled(model)
        {
            download(model)
        }
    }
    private func startSpeakerDownload(_ model: DiarizationModelDescriptor) {
        guard let speakerAssets else { return }
        let id = UUID()
        operationID = id
        operation = .download(model.id)
        progress = 0
        error = nil
        notice = nil
        operationTask = Task {
            do {
                try await speakerAssets.install(model) { received, total in
                    await self.setProgress(
                        received: received,
                        total: total,
                        operationID: id
                    )
                }
                finish(id)
                await refresh()
                startNextDownload()
            } catch {
                finish(id)
                await refresh()
                if Task.isCancelled || error is CancellationError
                    || (error as? ModelAssetError) == .cancelled
                {
                    notice = "Download cancelled."
                } else {
                    self.error = Self.message(error)
                }
                startNextDownload()
            }
        }
    }
    func remove(_ model: DiarizationModelDescriptor) {
        guard let speakerAssets, operation == nil, loaded else { return }
        let id = UUID()
        operationID = id
        operation = .remove(model.id)
        error = nil
        notice = nil
        operationTask = Task {
            do {
                try await speakerAssets.remove(model)
                finish(id)
                await refresh()
                startNextDownload()
            } catch {
                finish(id)
                await refresh()
                self.error = Self.message(error)
                startNextDownload()
            }
        }
    }
    func choose(_ id: String?, mode: TranscriptionMode) {
        guard let catalog, let inventory, loaded, operation == nil else {
            return
        }
        var next = defaults
        if mode == .live {
            next.liveModelID = id
        } else {
            next.fileModelID = id
        }
        guard next == next.reconciled(catalog: catalog, inventory: inventory)
        else {
            error = "Download a compatible model before selecting it."
            return
        }
        do {
            try store.save(next)
            defaults = next
            error = nil
            notice = nil
        } catch { self.error = "The selected default could not be saved." }
    }
    func download(_ descriptor: LocalModelDescriptor) {
        guard descriptor.integration == .available, descriptor.isTranscriptionModel,
            loaded, !isQueued(descriptor.id),
            operation != .download(descriptor.id)
        else { return }
        downloadQueue.append(.transcription(descriptor))
        startNextDownload()
    }
    func isQueued(_ id: String) -> Bool {
        downloadQueue.contains { $0.id == id }
    }
    func cancelQueued(_ id: String) { downloadQueue.removeAll { $0.id == id } }
    private func startNextDownload() {
        guard operation == nil, !downloadQueue.isEmpty else { return }
        switch downloadQueue.removeFirst() {
        case .transcription(let descriptor):
            startTranscriptionDownload(descriptor)
        case .speaker(let descriptor): startSpeakerDownload(descriptor)
        }
    }
    private func startTranscriptionDownload(_ descriptor: LocalModelDescriptor)
    {
        let id = UUID()
        operationID = id
        operation = .download(descriptor.id)
        progress = 0
        error = nil
        notice = nil
        operationTask = Task {
            do {
                try await assets.install(descriptor) { received, total in
                    guard total > 0 else { return }
                    await self.setProgress(
                        received: received,
                        total: total,
                        operationID: id
                    )
                }
                finish(id)
                await refresh()
                startNextDownload()
            } catch {
                finish(id)
                if Task.isCancelled || (error as? ModelAssetError) == .cancelled
                {
                    notice = "Download cancelled."
                } else {
                    self.error = Self.message(error)
                }
                startNextDownload()
            }
        }
    }
    func cancelDownload() {
        guard case .download = operation else { return }
        operationTask?.cancel()
    }
    func remove(_ descriptor: LocalModelDescriptor) {
        guard operation == nil, loaded else { return }
        let id = UUID()
        operationID = id
        operation = .remove(descriptor.id)
        error = nil
        notice = nil
        operationTask = Task {
            do {
                try await assets.remove(modelID: descriptor.id)
                finish(id)
                await refresh()
                startNextDownload()
            } catch {
                finish(id)
                self.error = Self.message(error)
                startNextDownload()
            }
        }
    }
    private func setProgress(received: Int64, total: Int64, operationID: UUID) {
        guard self.operationID == operationID else { return }
        let fraction = max(0, min(1, Double(received) / Double(total)))
        progress = max(progress ?? 0, fraction)
    }
    private func finish(_ id: UUID) {
        guard operationID == id else { return }
        operationID = nil
        operation = nil
        progress = nil
        operationTask = nil
    }
    private static func message(_ error: any Error) -> String {
        switch error as? ModelAssetError {
        case .inUse:
            return
                "This model is in use. Stop processing before removing or updating it."
        case .digestMismatch, .sizeMismatch, .invalidResponse:
            return
                "The downloaded file could not be verified. The previous model was kept."
        case .untrustedRedirect:
            return "The download was redirected to an untrusted address."
        case .storage:
            return
                "The model could not be saved. Check available disk space and try again."
        default: return "The model operation could not be completed. Try again."
        }
    }
}
