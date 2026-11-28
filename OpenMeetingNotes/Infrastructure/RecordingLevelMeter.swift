import Foundation
import Synchronization

/// Samples at most 256 Float32 values at 10 Hz. Only an aggregate level and
/// timestamp are retained; this is not an audio buffer or an audibility claim.
final class RecordingLevelMeter: Sendable {
    private let lastTime = Atomic<UInt64>(0)
    private let value = Atomic<UInt32>(0)
    private let received = Atomic<Bool>(false)
    nonisolated init() {}

    nonisolated func record(_ block: RecordingAudioBlock, at now: UInt64) {
        guard block.isValid else { return }
        let previous = lastTime.load(ordering: .relaxed)
        guard !received.load(ordering: .relaxed) || (now >= previous && now - previous >= 100_000_000) else { return }
        let count = block.samples.count / MemoryLayout<Float>.size
        let stride = max(1, count / 256)
        var sum: Double = 0, measured = 0
        block.samples.withUnsafeBytes { bytes in
            var index = 0
            while index < count && measured < 256 {
                let sample = bytes.loadUnaligned(fromByteOffset: index * MemoryLayout<Float>.size, as: Float.self)
                if sample.isFinite { sum += Double(sample) * Double(sample); measured += 1 }
                index += stride
            }
        }
        let level = measured > 0 ? Float(min(1, sqrt(sum / Double(measured)))) : 0
        value.store(level.bitPattern, ordering: .relaxed)
        lastTime.store(now, ordering: .relaxed)
        received.store(true, ordering: .releasing)
    }

    nonisolated func snapshot(at now: UInt64) -> (level: Float, received: Bool) {
        guard received.load(ordering: .acquiring) else { return (0, false) }
        let previous = lastTime.load(ordering: .relaxed)
        guard now >= previous, now - previous <= 500_000_000 else { return (0, true) }
        return (Float(bitPattern: value.load(ordering: .relaxed)), true)
    }
}

/// Converts linear RMS to the same -60...0 dB scale printed on the meter.
nonisolated enum AnalogMeterScale {
    static func fraction(for level: Double) -> Double {
        guard level.isFinite, level > 0 else { return 0 }
        return min(max((20 * log10(max(level, 0.001)) + 60) / 60, 0), 1)
    }
    static func angle(for level: Double) -> Double { -135 + 90 * fraction(for: level) }
}
