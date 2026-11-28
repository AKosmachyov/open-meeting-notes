import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

private final class ProcessCaptureMetrics: @unchecked Sendable {
    let callback = RecordingCallbackMetrics()
    let level = RecordingLevelMeter()
    let selectionGate = ProcessSelectionGate()
    let dropped = Atomic<Int>(0)
    let invalidTimestamp = Atomic<Int>(0)
    let invalidFormat = Atomic<Int>(0)
    let writerClosed = Atomic<Int>(0)
    let consumerDropped = Atomic<Int>(0)
    let consumerClosed = Atomic<Int>(0)
    let consumerInvalid = Atomic<Int>(0)
    let selectionChanged = Atomic<Bool>(false)
    let firstChangeHostNanoseconds = Atomic<UInt64>(UInt64.max)
    let monitoringUnavailable = Atomic<Bool>(false)
}

struct ProcessCaptureReport: Sendable {
    let callback: RecordingCallbackReport
    let level: Float
    let receivedAudio: Bool
    let droppedBlocks: Int
    let invalidTimestampBlocks: Int
    let invalidFormatBlocks: Int
    let writerClosedBlocks: Int
    let consumerDroppedBlocks: Int
    let consumerClosedBlocks: Int
    let consumerInvalidBlocks: Int
    let sourceSelectionChanged: Bool
    let sourceMonitoringUnavailable: Bool
    let sourceSuppressedBlocks: Int
    let sourceFailureStart: Double?
}

/// A single private, unmuted tap feeding the bounded recording writer ingress.
/// Unlike the activity monitor, this copies samples; callback cost and device
/// clock alignment must be measured before this is used for reliable recording.
final class ProcessAudioRecordingCapture: @unchecked Sendable {
    struct AudioError: Error { let status: OSStatus }
    enum CaptureError: Error { case emptySelection, invalidFormat, missingIOProc, alreadyRunning, selectionUncertain }
    private let controlQueue = DispatchQueue(label: "OpenMeetingNotes.process-recording.control")
    private let ioQueue = DispatchQueue(label: "OpenMeetingNotes.process-recording.io", qos: .userInteractive)
    private let watchQueue = DispatchQueue(label: "OpenMeetingNotes.process-recording.watch")
    private let resources = CaptureResourceStack()
    private let sourceID: UUID
    private let timeline: RecordingHostTimeline
    private let router: RecordingAudioRouter
    private let metrics = ProcessCaptureMetrics()
    // Accessed only on controlQueue.
    nonisolated(unsafe) private var active = false

    nonisolated init(sourceID: UUID, timeline: RecordingHostTimeline, router: RecordingAudioRouter) {
        self.sourceID = sourceID
        self.timeline = timeline
        self.router = router
    }

    nonisolated func report() -> ProcessCaptureReport {
        let level = metrics.level.snapshot(at: AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()))
        return ProcessCaptureReport(callback: metrics.callback.report(), level: level.level, receivedAudio: level.received, droppedBlocks: metrics.dropped.load(ordering: .relaxed),
                             invalidTimestampBlocks: metrics.invalidTimestamp.load(ordering: .relaxed),
                             invalidFormatBlocks: metrics.invalidFormat.load(ordering: .relaxed),
                             writerClosedBlocks: metrics.writerClosed.load(ordering: .relaxed),
                                consumerDroppedBlocks: metrics.consumerDropped.load(ordering: .relaxed),
                                consumerClosedBlocks: metrics.consumerClosed.load(ordering: .relaxed),
                                consumerInvalidBlocks: metrics.consumerInvalid.load(ordering: .relaxed),
                             sourceSelectionChanged: metrics.selectionChanged.load(ordering: .relaxed),
                             sourceMonitoringUnavailable: metrics.monitoringUnavailable.load(ordering: .relaxed),
                             sourceSuppressedBlocks: metrics.selectionGate.suppressedCount(),
                             sourceFailureStart: self.failureStart())
    }

    nonisolated private func failureStart() -> Double? {
        let timestamp = metrics.firstChangeHostNanoseconds.load(ordering: .relaxed)
        guard timestamp != UInt64.max else { return nil }
        return timeline.seconds(atHostNanoseconds: timestamp)
    }

    func start(processObjectIDs: [UInt32]?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            controlQueue.async {
                guard !self.active else { continuation.resume(throwing: CaptureError.alreadyRunning); return }
                do {
                    try self.resources.clear()
                    // nil explicitly requests system audio; an empty app selection remains invalid.
                    if let processObjectIDs, processObjectIDs.isEmpty { throw CaptureError.emptySelection }
                    let metrics = self.metrics
                    let timeline = self.timeline
                    let writerIngress = self.router.writer
                    let markUncertainCoverage: @Sendable () -> Void = {
                        let timestamp = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
                        _ = metrics.firstChangeHostNanoseconds.compareExchange(expected: UInt64.max, desired: timestamp, ordering: .relaxed)
                        if let start = timeline.seconds(atHostNanoseconds: timestamp) {
                            writerIngress.markSourceFailure(at: start)
                        }
                    }
                    if let processObjectIDs {
                        let watch = try ProcessSelectionWatch(ids: processObjectIDs, queue: self.watchQueue,
                            onChanged: {
                                metrics.selectionGate.close()
                                metrics.selectionChanged.store(true, ordering: .relaxed)
                                markUncertainCoverage()
                            },
                            onUnavailable: {
                                // Inability to verify the selected group means its
                                // coverage is unknown, not necessarily lost.
                                metrics.selectionGate.close()
                                metrics.monitoringUnavailable.store(true, ordering: .relaxed)
                                markUncertainCoverage()
                            })
                        self.resources.push { try watch.stop() }
                        guard metrics.selectionGate.isOpen() else { throw CaptureError.selectionUncertain }
                    }
                    let description: CATapDescription
                    if let processObjectIDs {
                        description = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
                    } else {
                        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                        var pid = ProcessInfo.processInfo.processIdentifier
                        var own = AudioObjectID(kAudioObjectUnknown)
                        var size = UInt32(MemoryLayout<AudioObjectID>.size)
                        let status = withUnsafePointer(to: &pid) { AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), $0, &size, &own) }
                        description = CATapDescription(stereoGlobalTapButExcludeProcesses: status == noErr && own != kAudioObjectUnknown ? [own] : [])
                    }
                    description.name = "OpenMeetingNotes recording"
                    description.isPrivate = true
                    description.muteBehavior = .unmuted
                    var tapID: AudioObjectID = 0
                    try Self.check(AudioHardwareCreateProcessTap(description, &tapID))
                    let acquiredTap = tapID
                    self.resources.push { try Self.check(AudioHardwareDestroyProcessTap(acquiredTap)) }
                    var format = AudioStreamBasicDescription()
                    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                    var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                    try Self.check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format))
                    guard format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                          format.mBitsPerChannel == 32, (1...8).contains(format.mChannelsPerFrame),
                          (8_000...192_000).contains(format.mSampleRate) else { throw CaptureError.invalidFormat }
                    let configuration: [String: Any] = [
                        kAudioAggregateDeviceNameKey: "OpenMeetingNotes recording",
                        kAudioAggregateDeviceUIDKey: UUID().uuidString,
                        kAudioAggregateDeviceIsPrivateKey: true,
                        kAudioAggregateDeviceTapAutoStartKey: true,
                        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]
                    ]
                    var deviceID: AudioObjectID = 0
                    try Self.check(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &deviceID))
                    let acquiredDevice = deviceID
                    self.resources.push { try Self.check(AudioHardwareDestroyAggregateDevice(acquiredDevice)) }
                    var ioProc: AudioDeviceIOProcID?
                    let sink = ProcessRecordingSink(sourceID: self.sourceID, timeline: self.timeline, router: self.router,
                                                    metrics: self.metrics, format: format)
                    try Self.check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, deviceID, self.ioQueue) { _, input, inputTime, _, _ in
                        sink.consume(input, timestamp: inputTime.pointee)
                    })
                    guard let proc = ioProc else { throw CaptureError.missingIOProc }
                    self.resources.push { try Self.check(AudioDeviceDestroyIOProcID(acquiredDevice, proc)) }
                    try Self.check(AudioDeviceStart(deviceID, proc))
                    self.resources.push { try Self.check(AudioDeviceStop(acquiredDevice, proc)) }
                    self.active = true
                    continuation.resume()
                } catch {
                    do { try self.resources.clear(); continuation.resume(throwing: error) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        }
    }

    func stop() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            controlQueue.async {
                do {
                    try self.resources.clear()
                    // AudioDeviceStop has stopped production; drain callbacks
                    // already queued before closing the writer or consumer.
                    self.ioQueue.async {
                        self.controlQueue.async {
                            self.active = false
                            continuation.resume()
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    nonisolated private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw AudioError(status: status) }
    }
}

/// Called serially by Core Audio on the IO queue. No disk or model work is
/// performed here; a bounded copy goes to the writer and all failures count.
private final class ProcessRecordingSink: @unchecked Sendable {
    private let sourceID: UUID
    private let timeline: RecordingHostTimeline
    private let router: RecordingAudioRouter
    private let metrics: ProcessCaptureMetrics
    private let format: AudioStreamBasicDescription

    init(sourceID: UUID, timeline: RecordingHostTimeline, router: RecordingAudioRouter,
         metrics: ProcessCaptureMetrics, format: AudioStreamBasicDescription) {
        self.sourceID = sourceID
        self.timeline = timeline
        self.router = router
        self.metrics = metrics
        self.format = format
    }

    func consume(_ input: UnsafePointer<AudioBufferList>, timestamp: AudioTimeStamp) {
        let began = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
        var budget: UInt64?
        defer { metrics.callback.record(start: began, end: AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()), budget: budget) }
        guard metrics.selectionGate.isOpen() else { metrics.selectionGate.recordSuppressed(); return }
        guard timestamp.mFlags.contains(.hostTimeValid),
              let start = timeline.seconds(atHostNanoseconds: AudioConvertHostTimeToNanos(timestamp.mHostTime)) else {
            _ = metrics.invalidTimestamp.wrappingAdd(1, ordering: .relaxed); return
        }
        guard let bytes = copyInterleavedFloatAudio(input, format: format) else {
            _ = metrics.invalidFormat.wrappingAdd(1, ordering: .relaxed); return
        }
        let block = RecordingAudioBlock(sourceID: sourceID, start: start, sampleRate: format.mSampleRate,
                                        channels: format.mChannelsPerFrame, samples: bytes)
        if block.isValid {
            budget = UInt64(Double(block.frameCount) / block.sampleRate * 1_000_000_000)
            metrics.level.record(block, at: began)
        }
        guard metrics.selectionGate.isOpen() else { metrics.selectionGate.recordSuppressed(); return }
        let offered = router.offer(block)
        switch offered.consumer {
        case .dropped: _ = metrics.consumerDropped.wrappingAdd(1, ordering: .relaxed)
        case .closed: _ = metrics.consumerClosed.wrappingAdd(1, ordering: .relaxed)
        case .invalid: _ = metrics.consumerInvalid.wrappingAdd(1, ordering: .relaxed)
        case .accepted, .none: break
        }
        switch offered.writer {
        case .accepted: break
        case .dropped: _ = metrics.dropped.wrappingAdd(1, ordering: .relaxed)
        case .invalid, .wrongSource: _ = metrics.invalidFormat.wrappingAdd(1, ordering: .relaxed)
        case .closed: _ = metrics.writerClosed.wrappingAdd(1, ordering: .relaxed)
        }
    }
}
