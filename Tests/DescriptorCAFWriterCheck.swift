import AVFoundation
import Foundation

@main struct DescriptorCAFWriterCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("descriptor-caf-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let meeting = UUID(), source = UUID(), chunk = UUID()
        let writer = try DescriptorCAFWriter(root: root, meetingID: meeting, sourceID: source,
                                             chunkID: chunk, sampleRate: 8000, channels: 2)
        let samples: [Float] = (0..<1600).map { Float(sin(Double($0 / 2) * 0.3455751919) * 0.25) }
        do { try writer.write(Data([0]), frames: 800); fatalError("Truncated PCM accepted") }
        catch DescriptorCAFWriter.FileError.incompleteWrite {}
        try writer.write(samples.withUnsafeBytes { Data($0) }, frames: 800)
        try writer.finalize()
        let directory = root.appendingPathComponent("audio/\(meeting.uuidString)/\(source.uuidString)")
        let url = directory.appendingPathComponent("\(chunk.uuidString).caf")
        let audio = try AVAudioFile(forReading: url)
        let pcm = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 800)!
        try audio.read(into: pcm)
        precondition(pcm.frameLength == 800 && pcm.format.channelCount == 2)
        precondition((0..<800).contains { abs(pcm.floatChannelData![0][$0]) > 0.1 })

        let collisionSource = UUID(), collisionChunk = UUID()
        let collision = try DescriptorCAFWriter(root: root, meetingID: meeting, sourceID: collisionSource,
                                                chunkID: collisionChunk, sampleRate: 8000, channels: 2)
        let collisionPath = root.appendingPathComponent("audio/\(meeting.uuidString)/\(collisionSource.uuidString)/\(collisionChunk.uuidString).caf")
        try Data("existing".utf8).write(to: collisionPath)
        try collision.write(samples.withUnsafeBytes { Data($0) }, frames: 800)
        do { try collision.finalize(); fatalError("Existing final file overwritten") }
        catch DescriptorCAFWriter.FileError.posix {}
        let preserved = try Data(contentsOf: collisionPath)
        precondition(preserved == Data("existing".utf8))

        let raceSource = UUID(), raceChunk = UUID()
        let raceWriter = try DescriptorCAFWriter(root: root, meetingID: meeting, sourceID: raceSource,
                                                 chunkID: raceChunk, sampleRate: 8000, channels: 2)
        let old = root.appendingPathComponent("audio/\(meeting.uuidString)/\(raceSource.uuidString)")
        let moved = root.appendingPathComponent("moved")
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.moveItem(at: old, to: moved)
        try fm.createSymbolicLink(at: old, withDestinationURL: outside)
        try raceWriter.write(samples.withUnsafeBytes { Data($0) }, frames: 800)
        try raceWriter.finalize()
        let outsideFiles = try fm.contentsOfDirectory(atPath: outside.path)
        precondition(outsideFiles.isEmpty)
        precondition(fm.fileExists(atPath: moved.appendingPathComponent("\(raceChunk.uuidString).caf").path))
        do {
            _ = try DescriptorCAFWriter(root: root, meetingID: meeting, sourceID: raceSource,
                                        chunkID: UUID(), sampleRate: 8000, channels: 2)
            fatalError("Symlink directory accepted")
        } catch DescriptorCAFWriter.FileError.unsafeDirectory {}
        let symlinkRoot = root.appendingPathComponent("root-link")
        try fm.createSymbolicLink(at: symlinkRoot, withDestinationURL: outside)
        do {
            _ = try DescriptorCAFWriter(root: symlinkRoot, meetingID: UUID(), sourceID: UUID(),
                                        chunkID: UUID(), sampleRate: 8000, channels: 1)
            fatalError("Symlink storage root accepted")
        } catch DescriptorCAFWriter.FileError.unsafeDirectory {}

        let attackedSource = UUID(), attackedChunk = UUID()
        let attackedWriter = try DescriptorCAFWriter(root: root, meetingID: meeting, sourceID: attackedSource,
                                                     chunkID: attackedChunk, sampleRate: 8000, channels: 2)
        let attackedDirectory = root.appendingPathComponent("audio/\(meeting.uuidString)/\(attackedSource.uuidString)")
        let staging = attackedDirectory.appendingPathComponent(".\(attackedChunk.uuidString).staging.caf")
        let target = outside.appendingPathComponent("target")
        try Data("unchanged".utf8).write(to: target)
        try fm.removeItem(at: staging)
        try fm.createSymbolicLink(at: staging, withDestinationURL: target)
        try attackedWriter.write(samples.withUnsafeBytes { Data($0) }, frames: 800)
        do { try attackedWriter.finalize(); fatalError("Replaced staging file accepted") }
        catch DescriptorCAFWriter.FileError.unsafeDirectory {}
        let targetData = try Data(contentsOf: target)
        precondition(targetData == Data("unchanged".utf8))
        print("Descriptor CAF writer checks passed")
    }
}
