import Foundation
import SwiftUI

/// Temporary signed-app harness for the isolated T011 synthetic retry fixture.
@main struct MyApp: App {
    @State private var status = "Checking retry fixture"
    var body: some Scene {
        WindowGroup("Retry fixture check") {
            Text(status).frame(width: 520, height: 180).task { await check() }
        }
    }
    @MainActor func check() async {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OMN-T011-Retry-Fixture")
        do {
            let store = LocalMeetingRepository(root: root)
            let meetings = try await store.list()
            guard meetings.count == 1, let meeting = meetings.first,
                  meeting.jobs.count == 2, meeting.jobs.first?.state == .failed,
                  meeting.jobs.last?.state == .completed, meeting.transcriptRevisions.count == 2,
                  meeting.transcriptRevisions.first?.text == "Previous fixture transcript",
                  let latest = meeting.transcriptRevisions.last, !latest.text.isEmpty,
                  latest.sourceAudioRevisionID == meeting.audioRevisionID,
                  latest.segments?.isEmpty == false,
                  let path = meeting.audio.first?.chunks.first?.relativePath,
                  try await store.audioURL(for: path) != nil else {
                status = "Retry fixture validation failed"; return
            }
            try FileManager.default.removeItem(at: root)
            status = "Retry fixture validation and cleanup passed"
        } catch { status = "Retry fixture validation failed" }
    }
}
