import Foundation

/// Reads a user-selected text file while holding its sandbox access grant.
actor MacTranscriptFileReader: TranscriptFileReading {
    func read(_ url: URL) async throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let piece = try handle.read(upToCount: 64 * 1024) ?? Data()
            if piece.isEmpty { return data }
            guard data.count + piece.count <= TranscriptImport.maximumBytes else { throw TranscriptImportError.tooLarge }
            data.append(piece)
        }
    }
}
