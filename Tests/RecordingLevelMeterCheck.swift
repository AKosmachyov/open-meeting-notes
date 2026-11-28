import Foundation

@main struct RecordingLevelMeterCheck {
    static func main() {
        let meter = RecordingLevelMeter(), source = UUID()
        func block(_ value: Float) -> RecordingAudioBlock {
            let samples = [Float](repeating: value, count: 800)
            return RecordingAudioBlock(sourceID: source, start: 0, sampleRate: 8000, channels: 1,
                                       samples: samples.withUnsafeBytes { Data($0) })
        }
        precondition(!meter.snapshot(at: 1).received)
        meter.record(block(0.25), at: 1_000_000_000)
        let first = meter.snapshot(at: 1_000_000_000)
        precondition(first.received && abs(first.level - 0.25) < 0.0001)
        meter.record(block(0.75), at: 1_050_000_000)
        precondition(abs(meter.snapshot(at: 1_050_000_000).level - 0.25) < 0.0001)
        meter.record(block(0.75), at: 1_100_000_000)
        precondition(abs(meter.snapshot(at: 1_100_000_000).level - 0.75) < 0.0001)
        let stale = meter.snapshot(at: 1_700_000_000)
        precondition(stale.received && stale.level == 0)
        precondition(AnalogMeterScale.angle(for: 0) == -135)
        precondition(AnalogMeterScale.angle(for: 1) == -45)
        precondition(AnalogMeterScale.angle(for: 0.25) > AnalogMeterScale.angle(for: 0.01))
        precondition(AnalogMeterScale.fraction(for: .nan) == 0 && AnalogMeterScale.fraction(for: .infinity) == 0)
        print("Recording level meter checks passed")
    }
}
