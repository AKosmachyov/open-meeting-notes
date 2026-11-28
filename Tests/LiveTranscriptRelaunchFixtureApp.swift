import AppKit
import Foundation
import OSLog
import SwiftUI

@MainActor final class LiveRelaunchDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "live-relaunch")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T021-Relaunch-Fixture")
        do {
            let repository = LocalMeetingRepository(root: root)
            let meetings = try await repository.list()
            if meetings.isEmpty {
                let id = UUID(), revision = UUID(), source = UUID()
                try await repository.save(Meeting(id: id, title: "Synthetic fixture", createdAt: .now,
                    audio: [.init(id: source, kind: "microphone", chunks: [])], audioRevisionID: revision))
                let store = try LiveTranscriptSidecarStore(root: root, meetingID: id, revisionID: revision, sourceIDs: [source])
                try await store.appendLiveFinal(meetingID: id, revisionID: revision,
                    segment: .init(id: UUID(), text: "synthetic live text", originalRange: .init(start: 0, end: 1), language: "en", sourceID: source))
                try await store.appendLiveGap(meetingID: id, revisionID: revision,
                    gap: .init(id: UUID(), sourceID: source, range: .init(start: 1, end: 2), reason: .dropped))
                log.notice("Live fixture saved; relaunch to inspect history")
            } else {
                let history = AppComposition(root: root).makeHistoryModel()
                await history.load()
                guard case .loaded(let loaded) = history.state, let meeting = loaded.first,
                      let live = try await history.liveTranscript(for: meeting),
                      live.segments.first?.text == "synthetic live text", live.gaps.count == 1 else {
                    throw TranscriptionError.invalidOutput
                }
                try FileManager.default.removeItem(at: root)
                log.notice("Live text and gap survived relaunch and loaded through history")
            }
        } catch {
            log.error("Live relaunch fixture failed: \(String(describing: error), privacy: .public)")
            try? FileManager.default.removeItem(at: root)
        }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(LiveRelaunchDelegate.self) var delegate
    var body: some Scene { Settings { Text("Live relaunch fixture") } }
}
