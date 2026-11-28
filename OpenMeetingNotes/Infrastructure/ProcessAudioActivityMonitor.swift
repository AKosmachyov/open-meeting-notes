import AudioToolbox
import CoreAudio
import Foundation

/// A private, unmuted process tap used only for a user-requested input check.
/// This is not the recording writer and does not retain audio samples.
final class ProcessAudioActivityMonitor: ProcessAudioActivityMonitoring, @unchecked Sendable {
    struct AudioError: Error { let status: OSStatus }
    enum MonitorError: Error { case emptySelection, invalidFormat, missingIOProc }
    private let controlQueue = DispatchQueue(label: "OpenMeetingNotes.process-monitor.control")
    private let ioQueue = DispatchQueue(label: "OpenMeetingNotes.process-monitor.io", qos: .userInteractive)
    private let resources = CaptureResourceStack()

    @MainActor func start(processObjectIDs: [UInt32], onLevel: @escaping @Sendable (Float) -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async {
                do {
                    try self.resources.clear()
                    // Never let an empty process list accidentally mean a global tap.
                    guard !processObjectIDs.isEmpty else { throw MonitorError.emptySelection }
                    let description = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
                    description.name = "OpenMeetingNotes audio check"
                    description.isPrivate = true
                    description.muteBehavior = .unmuted
                    var tapID: AudioObjectID = 0
                    try self.check(AudioHardwareCreateProcessTap(description, &tapID))
                    let acquiredTap = tapID
                    self.resources.push { try Self.checkStatus(AudioHardwareDestroyProcessTap(acquiredTap)) }
                    var format = AudioStreamBasicDescription()
                    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                    var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                    try self.check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format))
                    guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else { throw MonitorError.invalidFormat }
                    let configuration: [String: Any] = [
                        kAudioAggregateDeviceNameKey: "OpenMeetingNotes audio check",
                        kAudioAggregateDeviceUIDKey: UUID().uuidString,
                        kAudioAggregateDeviceIsPrivateKey: true,
                        kAudioAggregateDeviceTapAutoStartKey: true,
                        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]
                    ]
                    var deviceID: AudioObjectID = 0
                    try self.check(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &deviceID))
                    let acquiredDevice = deviceID
                    self.resources.push { try Self.checkStatus(AudioHardwareDestroyAggregateDevice(acquiredDevice)) }
                    var ioProc: AudioDeviceIOProcID?
                    let sink = ProcessLevelSink(onLevel: onLevel)
                    try self.check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, deviceID, self.ioQueue) { _, input, _, _, _ in
                        sink.consume(input)
                    })
                    guard let proc = ioProc else { throw MonitorError.missingIOProc }
                    self.resources.push { try Self.checkStatus(AudioDeviceDestroyIOProcID(acquiredDevice, proc)) }
                    try self.check(AudioDeviceStart(deviceID, proc))
                    self.resources.push { try Self.checkStatus(AudioDeviceStop(acquiredDevice, proc)) }
                    continuation.resume()
                } catch {
                    do { try self.resources.clear(); continuation.resume(throwing: error) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        }
    }

    @MainActor func stop() async throws {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async {
                do { try self.resources.clear(); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    nonisolated private func check(_ status: OSStatus) throws { try Self.checkStatus(status) }
    nonisolated private static func checkStatus(_ status: OSStatus) throws {
        guard status == noErr else { throw AudioError(status: status) }
    }


}

/// Invoked only on the monitor's serial IO queue; no samples leave the callback.
private final class ProcessLevelSink: @unchecked Sendable {
    private let onLevel: @Sendable (Float) -> Void
    private var lastUpdate = CFAbsoluteTimeGetCurrent()
    init(onLevel: @escaping @Sendable (Float) -> Void) { self.onLevel = onLevel }
    func consume(_ input: UnsafePointer<AudioBufferList>) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastUpdate >= 0.1 else { return }
        lastUpdate = now
        var sum: Float = 0
        var count = 0
        for buffer in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
            guard let data = buffer.mData else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            let sampleCount = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            for index in 0..<sampleCount { let sample = samples[index]; sum += sample * sample }
            count += sampleCount
        }
        guard count > 0 else { return }
        let rms = sqrt(sum / Float(count))
        onLevel(min(1, rms.isFinite ? rms : 0))
    }
}
