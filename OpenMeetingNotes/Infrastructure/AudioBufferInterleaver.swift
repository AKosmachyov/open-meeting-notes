import AudioToolbox
import Foundation

/// Copies supported Float32 input into interleaved PCM. Unsupported layouts fail
/// explicitly; callers must report the missing source interval.
nonisolated func copyInterleavedFloatAudio(_ input: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription) -> Data? {
    let channels = Int(format.mChannelsPerFrame)
    guard format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
          format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
          format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
          (1...8).contains(channels), format.mSampleRate.isFinite,
          (8_000...192_000).contains(format.mSampleRate) else { return nil }
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    guard !buffers.isEmpty else { return nil }
    let planar = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    let frames: Int
    if planar {
        guard format.mBytesPerFrame == MemoryLayout<Float>.size,
              buffers.count == channels, buffers.allSatisfy({ $0.mNumberChannels == 1 && $0.mData != nil }),
              let first = buffers.first, first.mDataByteSize % 4 == 0,
              buffers.allSatisfy({ $0.mDataByteSize == first.mDataByteSize }) else { return nil }
        frames = Int(first.mDataByteSize) / MemoryLayout<Float>.size
    } else {
        guard format.mBytesPerFrame == channels * MemoryLayout<Float>.size,
              buffers.count == 1, let first = buffers.first, first.mData != nil,
              first.mNumberChannels == format.mChannelsPerFrame,
              Int(first.mDataByteSize) % (channels * MemoryLayout<Float>.size) == 0 else { return nil }
        frames = Int(first.mDataByteSize) / (channels * MemoryLayout<Float>.size)
    }
    guard frames > 0, frames <= Int(format.mSampleRate * 2) else { return nil }
    var bytes = Data(count: frames * channels * MemoryLayout<Float>.size)
    bytes.withUnsafeMutableBytes { destination in
        guard let base = destination.baseAddress else { return }
        if planar {
            for channel in 0..<channels {
                let source = buffers[channel].mData!
                for frame in 0..<frames {
                    base.advanced(by: (frame * channels + channel) * MemoryLayout<Float>.size)
                        .copyMemory(from: source.advanced(by: frame * MemoryLayout<Float>.size), byteCount: MemoryLayout<Float>.size)
                }
            }
        } else if let source = buffers.first?.mData {
            base.copyMemory(from: source, byteCount: destination.count)
        }
    }
    return bytes
}
