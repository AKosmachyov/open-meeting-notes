import AppKit
import SwiftUI

@MainActor final class RecordingAppDelegate: NSObject, NSApplicationDelegate {
    weak var recordingModel: RecordingSessionModel?
    private var waitingForTermination = false

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication)
        -> NSApplication.TerminateReply
    {
        guard !waitingForTermination else { return .terminateLater }
        guard let recordingModel else { return .terminateNow }
        waitingForTermination = true
        Task { @MainActor in
            await recordingModel.prepareForTermination()
            finishTermination(sender)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            finishTermination(sender)
        }
        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication) {
        guard waitingForTermination else { return }
        waitingForTermination = false
        sender.reply(toApplicationShouldTerminate: true)
    }
}

@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(RecordingAppDelegate.self) private
        var appDelegate
    @Environment(\.openWindow) private var openWindow
    private let composition: AppComposition
    @State private var recordingModel: RecordingSessionModel
    @State private var captureModel: CaptureSourcesModel
    @State private var lifecycle: MacRecordingLifecycle

    init() {
        #if DEBUG
            let designPreview = CommandLine.arguments.contains(
                "--design-preview"
            )
            let composition = AppComposition(
                root: designPreview ? DesignPreviewFixture.prepare() : nil
            )
        #else
            let composition = AppComposition()
        #endif
        self.composition = composition
        let model = composition.makeRecordingSessionModel()
        _recordingModel = State(initialValue: model)
        _captureModel = State(
            initialValue: composition.makeCaptureSourcesModel()
        )
        _lifecycle = State(initialValue: MacRecordingLifecycle(model: model))
    }

    var body: some Scene {
        WindowGroup("Open Meeting Notes", id: "main") {
            ContentView(
                model: composition.makeHistoryModel(),
                captureModel: captureModel,
                recordingModel: recordingModel
            )
            .task {
                appDelegate.recordingModel = recordingModel
                await composition.recoverSeriesProfileCleanup()
            }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { openWindow(id: "settings") }
                    .keyboardShortcut(",")
            }
        }
        MenuBarExtra(
            "Open Meeting Notes",
            systemImage: recordingModel.state == .recording
                ? "record.circle.fill" : "waveform"
        ) {
            Text(recordingModel.menuStatus)
            Button("Open Open Meeting Notes") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            if recordingModel.state == .cleanupRequired {
                Button("Retry Cleanup") {
                    Task { await recordingModel.retryCleanup() }
                }.disabled(recordingModel.busy)
            }
            if recordingModel.state == .recording
                || recordingModel.state == .paused
            {
                Button("Stop and Save") { Task { await recordingModel.stop() } }
                    .disabled(recordingModel.busy)
            }
        }
        Window("Open Meeting Notes — Settings", id: "settings") {
            SettingsView(
                model: composition.makeLanguagePreferencesModel(),
                library: composition.makeModelLibraryModel(),
                providers: composition.makeProviderSettingsModel()
            )
        }
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .windowResizability(.contentMinSize)
    }
}
