import Foundation

@MainActor final class LevelRecorder {
    var values: [Float] = []
}

@main struct LevelDeliveryCheck {
    @MainActor static func main() async {
        let recorder = LevelRecorder()
        let delivery = CoalescingLevelDelivery { recorder.values.append($0) }
        for value in 0..<10_000 { delivery.submit(Float(value)) }
        precondition(recorder.values.isEmpty)
        await Task.yield()
        precondition(recorder.values == [9999], "A burst must produce one newest-value delivery")
        delivery.submit(12)
        await Task.yield()
        precondition(recorder.values == [9999, 12], "A later burst must still be delivered")
        print("Level delivery checks passed")
    }
}
