import AVFoundation
import Foundation

@main struct MacRecoveryAudioValidatorCheck {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-validation-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let good = root.appendingPathComponent("good.caf")
        let truncated = root.appendingPathComponent("truncated.caf")
        let corrupt = root.appendingPathComponent("corrupt.caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: good, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            buffer.frameLength = 4_800
            try file.write(from: buffer)
        }
        let data = try Data(contentsOf: good)
        try Data(data.prefix(data.count - 1000)).write(to: truncated)
        try Data("not audio".utf8).write(to: corrupt)
        let validator = MacRecoveryAudioValidator(), range = AudioRange(start: 0, end: 0.1)
        precondition(validator.validate(url: good, expectedRange: range) == .readable)
        precondition(validator.validate(url: nil, expectedRange: range) == .missing)
        precondition(validator.validate(url: root.appendingPathComponent("missing.caf"), expectedRange: range) == .missing)
        precondition(validator.validate(url: truncated, expectedRange: range) == .corrupt)
        precondition(validator.validate(url: corrupt, expectedRange: range) == .corrupt)
        precondition(validator.validate(url: good, expectedRange: AudioRange(start: 0, end: 1)) == .corrupt)
        print("Recovery audio validation checks passed")
    }
}
