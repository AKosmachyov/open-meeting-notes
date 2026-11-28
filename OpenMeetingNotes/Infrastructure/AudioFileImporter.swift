import AVFoundation
import AudioToolbox
import Darwin
import Foundation

/// Validates a private staged copy before creating history. Conversion writes
/// incrementally through the recording journal; a crash is recovered as an
/// interrupted recording rather than silently claiming a complete import.
actor AudioFileImporter {
    private let root: URL
    private let repository: LocalMeetingRepository
    private let deletion: DeleteMeeting
    init(root: URL, repository: LocalMeetingRepository, deletion: DeleteMeeting) {
        self.root = root; self.repository = repository; self.deletion = deletion
    }
    func run(url: URL, progress: @escaping @Sendable (Double) async -> Void) async throws -> UUID {
        let ext = url.pathExtension.lowercased()
        guard ["wav", "caf", "m4a"].contains(ext) else { throw AudioImportError.unsupported }
        let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let input = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw AudioImportError.invalidAudio }; defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0 else { throw AudioImportError.invalidAudio }
        guard info.st_size <= 4_294_967_295 else { throw AudioImportError.tooLarge }
        let staging = ImportAudioStaging(root: root), (copy, fd) = try staging.create(extension: ext)
        defer { close(fd); try? staging.discard(copy) }
        var total: Int64 = 0, bytes = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(input, &bytes, bytes.count)
            guard count >= 0 else { throw AudioImportError.invalidAudio }; if count == 0 { break }
            total += Int64(count); guard total <= 4_294_967_295 else { throw AudioImportError.tooLarge }
            try bytes.withUnsafeBytes { raw in
                var written = 0
                while written < count {
                    let n = Darwin.write(fd, raw.baseAddress!.advanced(by: written), count - written)
                    guard n > 0 else { throw AudioImportError.storage }; written += n
                }
            }
            await progress(0.2 * min(1, Double(total) / Double(info.st_size)))
        }
        guard total == info.st_size, fsync(fd) == 0 else { throw AudioImportError.invalidAudio }
        try validateContainer(copy, ext: ext)
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: copy, commonFormat: .pcmFormatFloat32, interleaved: false) }
        catch { throw AudioImportError.invalidAudio }
        let format = file.processingFormat, rate = format.sampleRate, channels = format.channelCount
        guard rate.isFinite, (8_000...192_000).contains(rate), (1...2).contains(channels), file.length > 0 else { throw AudioImportError.unsupported }
        let duration = Double(file.length) / rate
        guard duration <= 8 * 3600 else { throw AudioImportError.tooLong }
        // Decode all frames before creating a meeting: malformed input must not
        // produce a partially successful history entry.
        try await scan(file: file, progress: { p in await progress(0.2 + p * 0.3) })
        try Task.checkCancellation()
        file.framePosition = 0
        let meetingID = UUID(), sourceID = UUID(), revisionID = UUID()
        let title = String(url.deletingPathExtension().lastPathComponent.prefix(200)).trimmingCharacters(in: .whitespacesAndNewlines)
        let source = AudioSource(id: sourceID, kind: "imported", chunks: [])
        try await repository.save(.init(id: meetingID, title: title.isEmpty ? "Imported audio" : title, createdAt: .now, audio: [source], audioRevisionID: revisionID,
                                        recordingSession: .init(state: .recording, activeDuration: 0)))
        do {
            let writer = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID, sourceID: sourceID, sourceKind: "imported", committer: repository)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw AudioImportError.invalidAudio }
            var frames: AVAudioFramePosition = 0
            while frames < file.length {
                try Task.checkCancellation()
                let wanted = AVAudioFrameCount(min(AVAudioFramePosition(8192), file.length - frames))
                try file.read(into: buffer, frameCount: wanted)
                guard buffer.frameLength == wanted, let data = buffer.floatChannelData else { throw AudioImportError.invalidAudio }
                var interleaved = [Float](repeating: 0, count: Int(wanted) * Int(channels))
                for frame in 0..<Int(wanted) { for channel in 0..<Int(channels) { interleaved[frame * Int(channels) + channel] = data[channel][frame] } }
                let block = RecordingAudioBlock(sourceID: sourceID, start: Double(frames) / rate, sampleRate: rate, channels: channels, samples: interleaved.withUnsafeBytes { Data($0) })
                try await writer.append(block)
                frames += AVAudioFramePosition(wanted)
                await progress(0.5 + 0.5 * Double(frames) / Double(file.length))
            }
            try await writer.finish(at: duration)
            try await repository.updateRecordingSession(meetingID: meetingID, revisionID: revisionID, state: .finished, activeDuration: duration)
            return meetingID
        } catch {
            try? await repository.updateRecordingSession(meetingID: meetingID, revisionID: revisionID, state: .failed, activeDuration: 0)
            do { try await deletion(meetingID: meetingID) } catch { throw AudioImportError.cleanupRequired }
            if error is CancellationError { throw AudioImportError.cancelled }
            throw error
        }
    }
    private func validateContainer(_ url: URL, ext: String) throws {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { throw AudioImportError.invalidAudio }
        defer { AudioFileClose(file) }
        var type: AudioFileTypeID = 0, typeSize = UInt32(MemoryLayout<AudioFileTypeID>.size)
        var desc = AudioStreamBasicDescription(), descSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileGetProperty(file, kAudioFilePropertyFileFormat, &typeSize, &type) == noErr,
              AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &descSize, &desc) == noErr else { throw AudioImportError.invalidAudio }
        let valid = (ext == "wav" && type == kAudioFileWAVEType && desc.mFormatID == kAudioFormatLinearPCM) ||
                    (ext == "caf" && type == kAudioFileCAFType && desc.mFormatID == kAudioFormatLinearPCM) ||
                    (ext == "m4a" && type == kAudioFileM4AType && desc.mFormatID == kAudioFormatMPEG4AAC)
        guard valid else { throw AudioImportError.unsupported }
    }
    private func scan(file: AVAudioFile, progress: @escaping @Sendable (Double) async -> Void) async throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { throw AudioImportError.invalidAudio }
        var frames: AVAudioFramePosition = 0
        while frames < file.length {
            try Task.checkCancellation()
            let wanted = AVAudioFrameCount(min(AVAudioFramePosition(8192), file.length - frames))
            do { try file.read(into: buffer, frameCount: wanted) } catch { throw AudioImportError.invalidAudio }
            guard buffer.frameLength == wanted, let data = buffer.floatChannelData else { throw AudioImportError.invalidAudio }
            for channel in 0..<Int(file.processingFormat.channelCount) {
                guard UnsafeBufferPointer(start: data[channel], count: Int(wanted)).allSatisfy(\.isFinite) else { throw AudioImportError.invalidAudio }
            }
            frames += AVAudioFramePosition(wanted); await progress(Double(frames) / Double(file.length))
        }
    }
}
