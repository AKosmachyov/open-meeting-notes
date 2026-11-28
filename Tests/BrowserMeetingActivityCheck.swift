import Foundation
import Synchronization

private final class LevelSummary: Sendable {
    let peakBits = Atomic<UInt32>(0)
    let callbacks = Atomic<Int>(0)
    func receive(_ level: Float) {
        _ = callbacks.wrappingAdd(1, ordering: .relaxed)
        guard level.isFinite, level >= 0 else { return }
        let bits = level.bitPattern
        var current = peakBits.load(ordering: .relaxed)
        while bits > current {
            let result = peakBits.compareExchange(expected: current, desired: bits, ordering: .relaxed)
            if result.exchanged { break }
            current = result.original
        }
    }
}

/// Audio-only activity check for a user-supplied application group. No samples
/// are stored or transmitted; the user must supply non-sensitive test audio.
@main struct BrowserMeetingActivityCheck {
    @MainActor static func main() async throws {
        guard CommandLine.arguments.count == 2 else { fatalError("Pass a discovered application bundle group") }
        let group = CommandLine.arguments[1]
        let discovery = MacCaptureSourceDiscovery()
        let before = try discovery.applications()
        guard let source = before.first(where: { $0.id == group }), !source.processObjectIDs.isEmpty else {
            fatalError("Selected application has no discovered audio processes")
        }
        let summary = LevelSummary()
        let monitor = ProcessAudioActivityMonitor()
        try await monitor.start(processObjectIDs: source.processObjectIDs) { summary.receive($0) }
        do { try await Task.sleep(for: .seconds(4)) }
        catch { try? await monitor.stop(); throw error }
        try await monitor.stop()
        let after = try discovery.applications().first(where: { $0.id == group })
        print("group=\(group) selectedProcesses=\(source.processObjectIDs.count) outputActive=\(source.isOutputActive)")
        print("callbacks=\(summary.callbacks.load(ordering: .relaxed)) peak=\(Float(bitPattern: summary.peakBits.load(ordering: .relaxed)))")
        print("selectionStable=\(after?.processObjectIDs == source.processObjectIDs && after?.processIDs == source.processIDs)")
    }
}
