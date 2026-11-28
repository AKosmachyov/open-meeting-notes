import Foundation

@MainActor final class FakeDiscovery: CaptureSourceDiscovery {
    var micAccess: CaptureAuthorization = .notDetermined
    var micSources = [MicrophoneSource(id: "mic", name: "Microphone")]
    var appSources = [ApplicationAudioSource(id: "test.browser", processObjectIDs: [42, 43], processIDs: [44, 45], isOutputActive: true)]
    var failApps = false
    func microphoneAuthorization() -> CaptureAuthorization { micAccess }
    func requestMicrophoneAuthorization() async -> CaptureAuthorization { micAccess = .authorized; return micAccess }
    func microphones() throws -> [MicrophoneSource] { micSources }
    func applications() throws -> [ApplicationAudioSource] {
        if failApps { throw TestFailure.unavailable }
        return appSources
    }
}
@MainActor final class FakeMonitor: MicrophoneActivityMonitoring {
    var started = false
    func start(deviceID: String, onLevel: @escaping @Sendable (Float) -> Void) async throws { started = true; onLevel(0.5) }
    func stop() async { started = false }
}
@MainActor final class FakeProcessMonitor: ProcessAudioActivityMonitoring {
    var started = false
    var capturedIDs: [UInt32] = []
    var failStop = false
    var emitSamples = true
    var callback: (@Sendable (Float) -> Void)?
    func start(processObjectIDs: [UInt32], onLevel: @escaping @Sendable (Float) -> Void) async throws {
        started = true; capturedIDs = processObjectIDs; callback = onLevel
        if emitSamples { onLevel(0.25) }
    }
    func stop() async throws {
        if failStop { failStop = false; throw TestFailure.unavailable }
        started = false
    }
}
@MainActor final class DelayedProcessMonitor: ProcessAudioActivityMonitoring {
    private var ready = false
    private var readyWaiter: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    var started = false
    var starts = 0
    var callback: (@Sendable (Float) -> Void)?
    func start(processObjectIDs: [UInt32], onLevel: @escaping @Sendable (Float) -> Void) async throws {
        starts += 1
        callback = onLevel
        ready = true
        readyWaiter?.resume()
        readyWaiter = nil
        await withCheckedContinuation { gate = $0 }
        started = true
    }
    func waitUntilStarting() async {
        if ready { return }
        await withCheckedContinuation { readyWaiter = $0 }
    }
    func finishStart() { gate?.resume(); gate = nil }
    func stop() async throws { started = false }
}
@MainActor final class BlockingMicrophoneMonitor: MicrophoneActivityMonitoring {
    var stopping = false
    private var gate: CheckedContinuation<Void, Never>?
    func start(deviceID: String, onLevel: @escaping @Sendable (Float) -> Void) async throws {}
    func stop() async { stopping = true; await withCheckedContinuation { gate = $0 } }
    func finishStop() { gate?.resume(); gate = nil }
}
@MainActor final class ReorderedStopsMonitor: ProcessAudioActivityMonitoring {
    private(set) var stops: [CheckedContinuation<Void, Error>] = []
    func start(processObjectIDs: [UInt32], onLevel: @escaping @Sendable (Float) -> Void) async throws {}
    func stop() async throws { try await withCheckedThrowingContinuation { stops.append($0) } }
    func resolve(_ index: Int, failure: Bool) {
        if failure { stops[index].resume(throwing: TestFailure.unavailable) }
        else { stops[index].resume() }
    }
}
private enum TestFailure: Error { case unavailable }

@main struct CaptureSourcesCheck {
    @MainActor static func main() async {
        for name in ["", "com.apple.audio", "com.open.sky.helper", "Process 123", "CADefaultDeviceAggregate-71682-0", "OpenMeetingNotes recording"] {
            precondition(!isReadableCaptureSourceName(name))
        }
        precondition(isReadableCaptureSourceName("MacBook Pro Microphone") && isReadableCaptureSourceName("Microsoft Teams Audio"))
        for path in ["/System/Library/CoreServices/ControlCenter.app",
                     "/System/Library/CoreServices/PowerChime.app",
                     "/usr/libexec/audio-service.app"] {
            precondition(isSystemAudioService(bundleURL: URL(fileURLWithPath: path)))
        }
        for path in ["/Applications/Safari.app", "/System/Applications/Music.app",
                     "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app",
                     "/Applications/Control Center.app"] {
            precondition(!isSystemAudioService(bundleURL: URL(fileURLWithPath: path)))
        }
        let grouped = groupAudioProcesses([
            AudioProcess(objectID: 1, processID: 10, bundleIdentifier: "com.example.browser", isOutputActive: false),
            AudioProcess(objectID: 2, processID: 11, bundleIdentifier: "com.example.browser.helper", isOutputActive: true),
            AudioProcess(objectID: 3, processID: 12, bundleIdentifier: "com.example.browser.helper.renderer", isOutputActive: false),
            AudioProcess(objectID: 4, processID: 13, bundleIdentifier: "com.example.browser.helpertool", isOutputActive: false),
            AudioProcess(objectID: 5, processID: 14, bundleIdentifier: "com.example.other", isOutputActive: false)
        ])
        let browser = grouped.first { $0.id == "com.example.browser" }!
        precondition(browser.processObjectIDs == [1, 2, 3] && browser.isOutputActive)
        precondition(grouped.contains { $0.id == "com.example.browser.helpertool" } && grouped.count == 3)
        var namedBrowser = browser
        namedBrowser.displayName = "Browser"
        precondition(namedBrowser.matchesSearch("browser") && namedBrowser.matchesSearch("EXAMPLE") && namedBrowser.matchesSearch("11"))
        precondition(namedBrowser.matchesSearch("  ") && !namedBrowser.matchesSearch("unrelated"))
        let fake = FakeDiscovery()
        let monitor = FakeMonitor()
        let processMonitor = FakeProcessMonitor()
        let model = CaptureSourcesModel(discovery: fake, monitor: monitor, processMonitor: processMonitor)
        model.refresh()
        precondition(model.microphoneAccess == .notDetermined && model.applications.count == 1)
        precondition(model.selectedMicrophoneID == "mic" && model.selectedApplicationID == "test.browser")
        model.selectedApplicationID = nil
        model.refresh()
        precondition(model.selectedApplicationID == nil, "Refresh must preserve an explicit None selection")
        await model.requestMicrophone()
        precondition(model.microphoneAccess == .authorized)
        precondition(model.microphones.count == 1 && model.applications.count == 1)
        model.selectedMicrophoneID = "mic"
        await model.startMonitoring()
        precondition(model.monitoring && monitor.started)
        await model.stopMonitoring()
        precondition(!model.monitoring && !monitor.started && model.microphoneLevel == 0)
        model.selectedApplicationID = "test.browser"
        await model.startProcessMonitoring()
        precondition(model.processMonitoring && processMonitor.started && processMonitor.capturedIDs == [42, 43])
        processMonitor.failStop = true
        await model.stopProcessMonitoring()
        precondition(model.processMonitoring && model.processMonitorError && processMonitor.started)
        await model.stopProcessMonitoring()
        precondition(!model.processMonitoring && !model.processMonitorError && !processMonitor.started && model.processLevel == 0)
        await model.startProcessMonitoring()
        fake.appSources = [ApplicationAudioSource(id: "test.browser", processObjectIDs: [42, 99], processIDs: [44, 88], isOutputActive: true)]
        model.refresh()
        await Task.yield()
        await Task.yield()
        precondition(model.processSourceChanged && !model.processMonitoring && !processMonitor.started)
        fake.micSources = []
        fake.appSources = []
        model.refresh()
        precondition(model.selectedMicrophoneID == nil && model.selectedApplicationID == nil)
        fake.micAccess = .denied
        model.refresh()
        precondition(model.microphoneAccess == .denied)
        fake.failApps = true
        model.refresh()
        precondition(model.applicationError && model.applications.isEmpty)
        let routeDiscovery = FakeDiscovery()
        let builtIn = MicrophoneSource(id: "built-in", name: "MacBook Pro Microphone", isSystemDefault: true)
        let headphones = MicrophoneSource(id: "headphones", name: "Headset Microphone", isSystemDefault: true)
        let routeModel = CaptureSourcesModel(discovery: routeDiscovery, monitor: FakeMonitor(), processMonitor: FakeProcessMonitor())
        routeDiscovery.micSources = [builtIn]
        routeModel.refresh()
        precondition(routeModel.selectedMicrophoneID == builtIn.id)
        var otherBuiltIn = builtIn
        otherBuiltIn.isSystemDefault = false
        routeDiscovery.micSources = [otherBuiltIn, headphones]
        routeModel.refreshMicrophones(allowSelectionChanges: false)
        precondition(routeModel.selectedMicrophoneID == builtIn.id, "An active recording must retain its actual source")
        routeModel.refreshMicrophones()
        precondition(routeModel.selectedMicrophoneID == headphones.id, "Follow a changed macOS default without reopening the picker")
        routeDiscovery.micSources = [builtIn]
        routeModel.refreshMicrophones()
        precondition(routeModel.selectedMicrophoneID == builtIn.id, "Follow the default again when headphones disconnect")
        routeModel.selectedMicrophoneID = builtIn.id
        routeDiscovery.micSources = [otherBuiltIn, headphones]
        routeModel.refreshMicrophones()
        precondition(routeModel.selectedMicrophoneID == builtIn.id, "Preserve a manually selected microphone")
        routeModel.selectedMicrophoneID = nil
        routeModel.refreshMicrophones()
        precondition(routeModel.selectedMicrophoneID == nil, "Preserve an explicit None selection")
        let reconnectModel = CaptureSourcesModel(discovery: routeDiscovery, monitor: FakeMonitor(), processMonitor: FakeProcessMonitor())
        reconnectModel.refreshMicrophones()
        routeDiscovery.micSources = []
        reconnectModel.refreshMicrophones()
        precondition(reconnectModel.selectedMicrophoneID == nil)
        routeDiscovery.micSources = [builtIn]
        reconnectModel.refreshMicrophones()
        precondition(reconnectModel.selectedMicrophoneID == builtIn.id, "Recover automatic selection after all devices disappear")
        let noFrames = FakeProcessMonitor()
        noFrames.emitSamples = false
        let noFramesModel = CaptureSourcesModel(discovery: FakeDiscovery(), monitor: FakeMonitor(), processMonitor: noFrames)
        noFramesModel.refresh()
        noFramesModel.selectedApplicationID = "test.browser"
        await noFramesModel.startProcessMonitoring()
        try? await Task.sleep(for: .milliseconds(3200))
        precondition(noFramesModel.processNoSamples, "Missing callbacks must produce recovery guidance")
        noFrames.callback?(0)
        await Task.yield()
        precondition(!noFramesModel.processNoSamples, "Silent frames are different from no frames")
        await noFramesModel.stopProcessMonitoring()
        // A stop that finishes before a delayed start must not leak a later session.
        let delayed = DelayedProcessMonitor()
        let delayedDiscovery = FakeDiscovery()
        let delayedModel = CaptureSourcesModel(discovery: delayedDiscovery, monitor: FakeMonitor(), processMonitor: delayed)
        delayedModel.refresh()
        delayedModel.selectedApplicationID = "test.browser"
        let startup = Task { await delayedModel.startProcessMonitoring() }
        await delayed.waitUntilStarting()
        await delayedModel.stopProcessMonitoring()
        precondition(delayedModel.startingProcessMonitor, "A pending startup must keep new starts disabled")
        await delayedModel.startProcessMonitoring()
        precondition(delayed.starts == 1)
        delayed.finishStart()
        await startup.value
        precondition(!delayed.started && !delayedModel.processMonitoring && !delayedModel.startingProcessMonitor)
        delayed.callback?(0.9)
        await Task.yield()
        precondition(delayedModel.processLevel == 0, "Late callbacks must not update stopped state")
        let reordered = ReorderedStopsMonitor()
        let stopModel = CaptureSourcesModel(discovery: FakeDiscovery(), monitor: FakeMonitor(), processMonitor: reordered)
        stopModel.refresh()
        stopModel.selectedApplicationID = "test.browser"
        await stopModel.startProcessMonitoring()
        let oldStop = Task { await stopModel.stopProcessMonitoring() }
        for _ in 0..<1000 { if reordered.stops.count >= 1 { break }; await Task.yield() }
        precondition(reordered.stops.count >= 1)
        let newStop = Task { await stopModel.stopProcessMonitoring() }
        for _ in 0..<1000 { if reordered.stops.count >= 2 { break }; await Task.yield() }
        precondition(reordered.stops.count >= 2)
        reordered.resolve(1, failure: false)
        await newStop.value
        reordered.resolve(0, failure: true)
        await oldStop.value
        precondition(!stopModel.processMonitoring && !stopModel.processMonitorError && stopModel.stoppingProcessMonitorCount == 0, "Stale stop failure must not override later success")
        let slowMic = BlockingMicrophoneMonitor()
        let otherAudio = FakeProcessMonitor()
        let independentModel = CaptureSourcesModel(discovery: FakeDiscovery(), monitor: slowMic, processMonitor: otherAudio)
        independentModel.refresh()
        independentModel.selectedApplicationID = "test.browser"
        await independentModel.startProcessMonitoring()
        let stopBoth = Task { await independentModel.stopAllMonitoring() }
        for _ in 0..<1000 { if slowMic.stopping && !otherAudio.started { break }; await Task.yield() }
        precondition(slowMic.stopping && !otherAudio.started, "A slow microphone stop must not delay stopping app audio")
        slowMic.finishStop()
        await stopBoth.value
        print("Capture source model checks passed")
    }
}
