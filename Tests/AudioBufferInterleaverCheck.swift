import AudioToolbox
import Foundation

@main struct AudioBufferInterleaverCheck {
    static func main() {
        var left: [Float] = [0.1, 0.2, 0.3]
        var right: [Float] = [0.4, 0.5, 0.6]
        let byteCount = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
        let allocation = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { allocation.deallocate() }
        let list = allocation.assumingMemoryBound(to: AudioBufferList.self)
        list.pointee.mNumberBuffers = 2
        var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        left.withUnsafeMutableBytes { leftBytes in
            right.withUnsafeMutableBytes { rightBytes in
                let buffers = UnsafeMutableAudioBufferListPointer(list)
                buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(leftBytes.count), mData: leftBytes.baseAddress)
                buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rightBytes.count), mData: rightBytes.baseAddress)
                let result = copyInterleavedFloatAudio(UnsafePointer(list), format: format)!
                let actual = result.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                precondition(actual == [0.1, 0.4, 0.2, 0.5, 0.3, 0.6])
                buffers[1].mDataByteSize -= 4
                precondition(copyInterleavedFloatAudio(UnsafePointer(list), format: format) == nil)
            }
        }
        var packed: [Float] = [0.2, 0.3, 0.4, 0.5]
        list.pointee.mNumberBuffers = 1
        format.mFormatFlags = kAudioFormatFlagIsFloat
        format.mBytesPerFrame = 8
        let expectedPacked = packed
        packed.withUnsafeMutableBytes { raw in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            buffers[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            let result = copyInterleavedFloatAudio(UnsafePointer(list), format: format)!
            precondition(result.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } == expectedPacked)
            format.mFormatFlags |= kAudioFormatFlagIsBigEndian
            precondition(copyInterleavedFloatAudio(UnsafePointer(list), format: format) == nil)
        }
        print("Audio buffer interleaving checks passed")
    }
}
