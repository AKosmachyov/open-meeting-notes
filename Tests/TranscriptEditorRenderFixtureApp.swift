import AppKit
import OSLog
import SwiftUI

@MainActor final class TranscriptRenderDelegate: NSObject, NSApplicationDelegate {
    let log = Logger(subsystem: "dev.openmeetingnotes.fixture", category: "transcript-render")
    func applicationDidFinishLaunching(_ notification: Notification) { Task { await check(); NSApp.terminate(nil) } }
    func check() async {
        do {
            let source = UUID(), audio = UUID(), meetingID = UUID()
            let original = TimedTranscriptSegment(id: UUID(), text: "A synthetic sentence.", originalRange: .init(start: 1, end: 3), language: "en", sourceID: source)
            let revised = TimedTranscriptSegment(id: original.id, text: "A corrected sentence.", originalRange: original.originalRange, language: "en", sourceID: source, isTimingUncertain: true)
            let old = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil, text: original.text, segments: [original])
            let current = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil, text: revised.text, segments: [revised], origin: .manual, parentRevisionID: old.id, createdAt: .now)
            let meeting = Meeting(id: meetingID, title: "Synthetic meeting", createdAt: .now, audio: [.init(id: source, kind: "microphone", chunks: [])], audioRevisionID: audio, transcriptRevisions: [old, current], notes: [.init(id: UUID(), transcriptRevisionID: old.id, text: "Example note", isStale: true)])
            func render<V: View>(_ view: V, name: String) throws {
                let renderer = ImageRenderer(content: view)
                guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]), png.count > 1000 else { throw TranscriptionError.invalidOutput }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("omn-t025-\(name).png")
                try png.write(to: url, options: .atomic)
                log.notice("Rendered \(name, privacy: .public) to \(url.path, privacy: .public)")
            }
            try render(MeetingDetailView(meeting: meeting).frame(width: 760, height: 800), name: "detail")
            try render(TranscriptEditorRow(segment: revised, source: meeting.audio.first, text: .constant(revised.text), editing: true).padding().frame(width: 650, height: 150), name: "editing")
            log.notice("Transcript detail, version selector, stale note and editable uncertain-timing row rendered")
        } catch { log.error("Transcript render fixture failed: \(String(describing: error), privacy: .public)") }
    }
}
@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(TranscriptRenderDelegate.self) var delegate
    var body: some Scene { Settings { Text("Transcript render fixture") } }
}
