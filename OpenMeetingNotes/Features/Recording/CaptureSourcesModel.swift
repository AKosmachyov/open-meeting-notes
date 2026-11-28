import Foundation
import Observation

@MainActor @Observable
final class CaptureSourcesModel {
    private let discovery: any CaptureSourceDiscovery
    private let monitor: any MicrophoneActivityMonitoring
    private let processMonitor: any ProcessAudioActivityMonitoring
    private(set) var processMonitoring = false
    private(set) var startingProcessMonitor = false
    private(set) var stoppingProcessMonitorCount = 0
    private(set) var processLevel: Float = 0
    private(set) var processNoSamples = false
    private var processReceivedSamples = false
    private(set) var processMonitorError = false
    private(set) var processSourceChanged = false
    private var processMonitorGeneration = 0
    private(set) var monitoring = false
    private(set) var startingMonitor = false
    private(set) var stoppingMonitorCount = 0
    private(set) var microphoneLevel: Float = 0
    private(set) var monitorError = false
    private var monitorGeneration = 0
    private(set) var microphoneAccess: CaptureAuthorization = .notDetermined
    private(set) var microphones: [MicrophoneSource] = []
    private(set) var applications: [ApplicationAudioSource] = []
    private(set) var microphoneError = false
    private(set) var applicationError = false
    private var followsSystemMicrophone = true
    private var choseInitialApplication = false
    var selectedMicrophoneID: String? {
        didSet { followsSystemMicrophone = false }
    }
    var selectedApplicationID: String?

    init(discovery: any CaptureSourceDiscovery, monitor: any MicrophoneActivityMonitoring, processMonitor: any ProcessAudioActivityMonitoring) {
        self.discovery = discovery
        self.monitor = monitor
        self.processMonitor = processMonitor
    }

    func refresh(allowMicrophoneSelectionChanges: Bool = true) {
        refreshMicrophones(allowSelectionChanges: allowMicrophoneSelectionChanges)
        refreshApplications()
    }

    /// Keep automatic selection aligned with macOS until a person chooses a source.
    /// Freeze selection during a recording so the label describes its actual input.
    func refreshMicrophones(allowSelectionChanges: Bool = true) {
        microphoneAccess = discovery.microphoneAuthorization()
        if microphoneAccess != .authorized && (monitoring || startingMonitor) {
            Task { await stopMonitoring() }
        }
        do {
            let found = try discovery.microphones()
            if microphones != found { microphones = found }
            microphoneError = false
            guard allowSelectionChanges, !monitoring, !startingMonitor, stoppingMonitorCount == 0 else { return }
            if followsSystemMicrophone, let source = microphones.first(where: \.isSystemDefault) ?? microphones.first {
                if selectedMicrophoneID != source.id {
                    selectedMicrophoneID = source.id
                    followsSystemMicrophone = true
                }
            }
            if let id = selectedMicrophoneID, !microphones.contains(where: { $0.id == id }) {
                let wasFollowing = followsSystemMicrophone
                selectedMicrophoneID = nil
                followsSystemMicrophone = wasFollowing
            }
        } catch {
            microphones = []
            microphoneError = true
            if allowSelectionChanges {
                let wasFollowing = followsSystemMicrophone
                selectedMicrophoneID = nil
                followsSystemMicrophone = wasFollowing
            }
        }
    }

    private func refreshApplications() {
        do {
            let previous = applications.first(where: { $0.id == selectedApplicationID })
            let found = try discovery.applications()
            if applications != found { applications = found }
            if (processMonitoring || startingProcessMonitor), let previous {
                let current = found.first(where: { $0.id == previous.id })
                if current?.processObjectIDs != previous.processObjectIDs || current?.processIDs != previous.processIDs {
                    processSourceChanged = true
                    if stoppingProcessMonitorCount == 0 { Task { await stopProcessMonitoring() } }
                }
            }
            applicationError = false
            if !choseInitialApplication, let source = applications.first(where: \.isOutputActive) ?? applications.first {
                selectedApplicationID = source.id
                choseInitialApplication = true
            }
            if let id = selectedApplicationID, !applications.contains(where: { $0.id == id }) { selectedApplicationID = nil }
        } catch {
            applications = []
            applicationError = true
            selectedApplicationID = nil
        }
    }

    func startMonitoring() async {
        guard microphoneAccess == .authorized, !monitoring, !startingMonitor, stoppingMonitorCount == 0, let id = selectedMicrophoneID else { return }
        startingMonitor = true
        monitorGeneration += 1
        let generation = monitorGeneration
        monitorError = false
        do {
            let delivery = CoalescingLevelDelivery { [weak self] level in
                guard let self, self.monitorGeneration == generation else { return }
                self.microphoneLevel = level
            }
            try await monitor.start(deviceID: id) { level in delivery.submit(level) }
            guard generation == monitorGeneration else {
                // A stop can finish before an asynchronous adapter finishes starting.
                // Keep starts disabled until a second cleanup has completed.
                await stopMonitoring()
                startingMonitor = false
                return
            }
            startingMonitor = false
            monitoring = true
        } catch {
            guard generation == monitorGeneration else {
                await stopMonitoring()
                startingMonitor = false
                return
            }
            startingMonitor = false
            monitoring = false
            monitorError = true
        }
    }

    func stopMonitoring() async {
        monitorGeneration += 1
        let generation = monitorGeneration
        monitoring = false
        microphoneLevel = 0
        stoppingMonitorCount += 1
        do {
            try await monitor.stop()
            if generation == monitorGeneration { monitoring = false; monitorError = false }
        } catch {
            if generation == monitorGeneration { monitoring = true; monitorError = true }
        }
        stoppingMonitorCount -= 1
    }

    func startProcessMonitoring() async {
        guard !processMonitoring, !startingProcessMonitor, stoppingProcessMonitorCount == 0, let id = selectedApplicationID,
              let source = applications.first(where: { $0.id == id }), !source.processObjectIDs.isEmpty else { return }
        startingProcessMonitor = true
        processMonitorGeneration += 1
        let generation = processMonitorGeneration
        processMonitorError = false
        processSourceChanged = false
        processNoSamples = false
        processReceivedSamples = false
        do {
            let delivery = CoalescingLevelDelivery { [weak self] level in
                guard let self, self.processMonitorGeneration == generation else { return }
                self.processLevel = level
                self.processReceivedSamples = true
                self.processNoSamples = false
            }
            try await processMonitor.start(processObjectIDs: source.processObjectIDs) { level in delivery.submit(level) }
            guard generation == processMonitorGeneration else {
                await stopProcessMonitoring()
                startingProcessMonitor = false
                return
            }
            startingProcessMonitor = false
            processMonitoring = true
            Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.processMonitorGeneration == generation, self.processMonitoring else { return }
                self.processNoSamples = !self.processReceivedSamples
            }
        } catch {
            guard generation == processMonitorGeneration else {
                await stopProcessMonitoring()
                startingProcessMonitor = false
                return
            }
            startingProcessMonitor = false
            // Partial setup may still own resources; expose Stop so cleanup can be retried.
            processMonitoring = true
            processMonitorError = true
        }
    }

    func stopProcessMonitoring() async {
        processMonitorGeneration += 1
        let generation = processMonitorGeneration
        processMonitoring = false
        processLevel = 0
        processNoSamples = false
        processReceivedSamples = false
        stoppingProcessMonitorCount += 1
        do {
            try await processMonitor.stop()
            if generation == processMonitorGeneration { processMonitoring = false; processMonitorError = false }
        } catch {
            if generation == processMonitorGeneration { processMonitoring = true; processMonitorError = true }
        }
        stoppingProcessMonitorCount -= 1
    }

    /// Neither source's cleanup should delay starting cleanup of the other.
    func stopAllMonitoring() async {
        async let microphone: Void = stopMonitoring()
        async let application: Void = stopProcessMonitoring()
        _ = await (microphone, application)
    }

    func requestMicrophone() async {
        _ = await discovery.requestMicrophoneAuthorization()
        refresh()
    }
}
