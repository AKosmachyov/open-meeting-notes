import Foundation
@main struct TranscriptImportCheck {
    static func main() throws {
        let plain = try TranscriptImport.plain(Data("\u{feff}hello\nworld".utf8))
        precondition(plain.text == "hello\nworld" && plain.segments == nil)
        let timeline = try ActiveAudioTimeline(originalDuration: 30, activeRange: .init(start: 10, end: 20))
        let text = "WEBVTT\n\n00:00:00.250 --> 00:00:01.500\n<v Alex>Hello &amp; welcome</v>\n\n00:00:01.000 --> 00:00:02.500\nAnother voice\n"
        let imported = try TranscriptImport.webVTT(Data(text.utf8), timeline: timeline), segments = imported.segments!
        precondition(segments.count == 2 && segments[0].text == "Hello & welcome" && segments[0].unverifiedSpeakerLabel == "Alex" && segments[0].sourceID == nil)
        precondition(segments[0].originalRange == .init(start: 10.25, end: 11.5) && segments[1].originalRange == .init(start: 11, end: 12.5))
        for invalid in ["WEBVTT\n\n00:00:00.000 --> 00:00:11.000\nToo long\n", "WEBVTT\n\n00:00:02.000 --> 00:00:01.000\nInvalid\n", "WEBVTT\n\n00:00:01.000 --> 00:00:02.000 line:20%\nUnsupported\n", "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n<b>Markup</b>\n"] {
            do { _ = try TranscriptImport.webVTT(Data(invalid.utf8), timeline: timeline); fatalError("invalid VTT accepted") } catch is TranscriptImportError {}
        }
        do { _ = try TranscriptImport.plain(Data([0xff])); fatalError("invalid UTF-8 accepted") } catch TranscriptImportError.invalidUTF8 {}
        print("Transcript import parser checks passed")
    }
}
