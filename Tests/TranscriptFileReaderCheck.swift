import Foundation

@main struct TranscriptFileReaderCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-transcript-reader-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("input.txt")
        let bytes = Data("fixture text".utf8)
        try bytes.write(to: url)
        let reader = MacTranscriptFileReader()
        let read = try await reader.read(url)
        let original = try Data(contentsOf: url)
        precondition(read == bytes && original == bytes)
        try Data(repeating: 65, count: TranscriptImport.maximumBytes + 1).write(to: url)
        do { _ = try await reader.read(url); fatalError("oversize file accepted") }
        catch TranscriptImportError.tooLarge {}
        print("Transcript file reader checks passed")
    }
}
