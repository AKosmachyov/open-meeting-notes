import AVFoundation
import Foundation

/// Converts one contiguous captured source window into the model's mono 16 kHz input.
nonisolated enum LiveSpeakerAudioConverter {
    static func convert(_ blocks: [RecordingAudioBlock]) throws -> [Float] {
        guard let first = blocks.first,
              let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: first.sampleRate, channels: first.channels, interleaved: true),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target) else { throw DiarizationError.invalidInput }
        var result: [Float] = []
        for block in blocks {
            guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(block.frameCount)),
                  let bytes = input.mutableAudioBufferList.pointee.mBuffers.mData,
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(ceil(Double(block.frameCount) * 16_000 / block.sampleRate) + 256)) else { throw DiarizationError.invalidInput }
            input.frameLength = AVAudioFrameCount(block.frameCount)
            block.samples.withUnsafeBytes { if let base = $0.baseAddress { memcpy(bytes, base, $0.count) } }
            var supplied = false, error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return input
            }
            guard error == nil, status != .error, let channel = output.floatChannelData?[0] else { throw DiarizationError.failed }
            result.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        }
        if let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in state.pointee = .endOfStream; return nil }
            guard error == nil, status != .error, let channel = output.floatChannelData?[0] else { throw DiarizationError.failed }
            result.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        }
        return result
    }
}
