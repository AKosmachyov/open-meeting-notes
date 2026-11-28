import AVFoundation
import AudioToolbox
import CoreMedia
import CoreAudio
import Foundation
import OSLog
import Synchronization

private final class MicrophoneCaptureMetrics: @unchecked Sendable {
    let callback = RecordingCallbackMetrics()
    let level = RecordingLevelMeter()
    let dropped = Atomic<Int>(0)
    let invalidTimestamp = Atomic<Int>(0)
    let invalidFormat = Atomic<Int>(0)
    let writerClosed = Atomic<Int>(0)
    let consumerDropped = Atomic<Int>(0)
    let consumerClosed = Atomic<Int>(0)
    let consumerInvalid = Atomic<Int>(0)
}

struct MicrophoneCaptureReport: Sendable {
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
    let sourceInterruptions: Int
    let sourceRuntimeErrors: Int
    let sourceFailureStart: Double?
}

/// The delegate does not write files or await processing. Its bounded ingress
/// reports overload immediately; the writer derives missing intervals from
/// calibrated timestamps. Samples are not logged.
private final class MicrophoneSampleReceiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    // The immutable session reference is published before callbacks begin;
    // AVCaptureSession owns and synchronizes its clock across its queues.
    nonisolated(unsafe) private let session: AVCaptureSession
    private let router: RecordingAudioRouter
    private let sourceID: UUID
    private let timeline: RecordingHostTimeline
    private let metrics: MicrophoneCaptureMetrics

    nonisolated init(session: AVCaptureSession, router: RecordingAudioRouter, sourceID: UUID,
                     timeline: RecordingHostTimeline, metrics: MicrophoneCaptureMetrics) {
        self.session = session
        self.router = router
        self.sourceID = sourceID
        self.timeline = timeline
        self.metrics = metrics
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let began = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
        var budget: UInt64?
        defer { metrics.callback.record(start: began, end: AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()), budget: budget) }
        guard let sourceClock = session.synchronizationClock else {
            _ = metrics.invalidTimestamp.wrappingAdd(1, ordering: .relaxed); return
        }
        let hostTime = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), from: sourceClock, to: CMClockGetHostTimeClock())
        guard hostTime.isValid, hostTime.isNumeric,
              let start = timeline.seconds(atHostNanoseconds: AudioConvertHostTimeToNanos(CMClockConvertHostTimeToSystemUnits(hostTime))) else {
            _ = metrics.invalidTimestamp.wrappingAdd(1, ordering: .relaxed); return
        }
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0, format.mBitsPerChannel == 32,
              let buffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            _ = metrics.invalidFormat.wrappingAdd(1, ordering: .relaxed); return
        }
        let count = CMBlockBufferGetDataLength(buffer)
        guard count > 0, count <= 12_288_000 else { _ = metrics.invalidFormat.wrappingAdd(1, ordering: .relaxed); return }
        var bytes = Data(count: count)
        let result = bytes.withUnsafeMutableBytes { target in
            CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: count, destination: target.baseAddress!)
        }
        guard result == kCMBlockBufferNoErr else { _ = metrics.invalidFormat.wrappingAdd(1, ordering: .relaxed); return }
        let block = RecordingAudioBlock(sourceID: sourceID, start: start, sampleRate: format.mSampleRate,
                                        channels: format.mChannelsPerFrame, samples: bytes)
        if block.isValid {
            budget = UInt64(Double(block.frameCount) / block.sampleRate * 1_000_000_000)
            metrics.level.record(block, at: began)
        }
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

/// Control and sample queues are separate: stopping a session cannot wait on a
/// delegate callback that is queued behind the stop call itself.
final class MicrophoneRecordingCapture: @unchecked Sendable {
    enum CaptureError: Error { case permissionDenied, unavailable, configurationFailed }
    private let controlQueue = DispatchQueue(label: "OpenMeetingNotes.microphone-recording.control")
    private let sampleQueue = DispatchQueue(label: "OpenMeetingNotes.microphone-recording.samples")
    private let router: RecordingAudioRouter
    private let sourceID: UUID
    private let timeline: RecordingHostTimeline
    private let metrics = MicrophoneCaptureMetrics()
    private let interruptionTracker: MicrophoneInterruptionTracker
    nonisolated(unsafe) private var session: AVCaptureSession?
    nonisolated(unsafe) private var receiver: MicrophoneSampleReceiver?
    // Accessed on controlQueue; notification closures only touch atomics.
    nonisolated(unsafe) private var events: MicrophoneSessionEvents?
    nonisolated(unsafe) private var voiceEngine: AVAudioEngine?
    nonisolated(unsafe) private var voiceObserver: NSObjectProtocol?
    private let echoCancellation: Bool

    nonisolated init(sourceID: UUID, timeline: RecordingHostTimeline, router: RecordingAudioRouter, echoCancellation: Bool = true) {
        self.sourceID = sourceID
        self.timeline = timeline
        self.router = router
        self.echoCancellation = echoCancellation
        let ingress = router.writer
        self.interruptionTracker = MicrophoneInterruptionTracker(timeline: timeline, marker: ingress.sourceFailureMarker,
            now: { AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) },
            persist: { ingress.markSourceFailure(at: $0) })
    }

    nonisolated func report() -> MicrophoneCaptureReport {
        let interruption = interruptionTracker.report()
        let level = metrics.level.snapshot(at: AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()))
        return MicrophoneCaptureReport(callback: metrics.callback.report(), level: level.level, receivedAudio: level.received, droppedBlocks: metrics.dropped.load(ordering: .relaxed),
                                invalidTimestampBlocks: metrics.invalidTimestamp.load(ordering: .relaxed),
                                invalidFormatBlocks: metrics.invalidFormat.load(ordering: .relaxed),
                                writerClosedBlocks: metrics.writerClosed.load(ordering: .relaxed),
                                consumerDroppedBlocks: metrics.consumerDropped.load(ordering: .relaxed),
                                consumerClosedBlocks: metrics.consumerClosed.load(ordering: .relaxed),
                                consumerInvalidBlocks: metrics.consumerInvalid.load(ordering: .relaxed),
                                sourceInterruptions: interruption.interruptions,
                                sourceRuntimeErrors: interruption.errors, sourceFailureStart: interruption.failureStart)
    }

    func start(deviceID: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            controlQueue.async {
                do {
                    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw CaptureError.permissionDenied }
                    guard self.session == nil, self.voiceEngine == nil else { throw CaptureError.configurationFailed }
                    guard let device = AVCaptureDevice(uniqueID: deviceID), device.isConnected else { throw CaptureError.unavailable }
                    if self.echoCancellation {
                        do {
                            try self.startVoiceProcessing(deviceID: deviceID)
                            continuation.resume()
                            return
                        } catch {
                            Logger(subsystem: "OpenMeetingNotes", category: "microphone-recording")
                                .notice("Voice processing unavailable for the selected route. Using standard microphone capture.")
                        }
                    }
                    let session = AVCaptureSession()
                    let input = try AVCaptureDeviceInput(device: device)
                    let output = AVCaptureAudioDataOutput()
                    output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
                                            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
                    guard session.canAddInput(input), session.canAddOutput(output) else { throw CaptureError.configurationFailed }
                    session.addInput(input)
                    session.addOutput(output)
                    let receiver = MicrophoneSampleReceiver(session: session, router: self.router, sourceID: self.sourceID,
                                                            timeline: self.timeline, metrics: self.metrics)
                    output.setSampleBufferDelegate(receiver, queue: self.sampleQueue)
                    let tracker = self.interruptionTracker
                    self.events = MicrophoneSessionEvents(session: session,
                        onInterruption: { tracker.interrupted() },
                        onRuntimeError: { tracker.runtimeError() })
                    self.receiver = receiver
                    self.session = session
                    session.startRunning()
                    guard session.isRunning else {
                        self.removeObservers()
                        self.session = nil; self.receiver = nil
                        throw CaptureError.configurationFailed
                    }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Voice processing uses the system input/output route. Do not silently
    /// substitute it for a different microphone selected in the app.
    private nonisolated func startVoiceProcessing(deviceID: String) throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var defaultDevice = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &defaultDevice) == noErr else { throw CaptureError.unavailable }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(defaultDevice, &address, 0, nil, &size, &uid) == noErr,
              let uid, uid.takeRetainedValue() as String == deviceID else { throw CaptureError.unavailable }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        input.isVoiceProcessingAGCEnabled = false
        input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        let format = input.outputFormat(forBus: 0)
        guard format.commonFormat == .pcmFormatFloat32, format.channelCount > 0,
              (8_000...192_000).contains(format.sampleRate) else { throw CaptureError.configurationFailed }
        let router = self.router, sourceID = self.sourceID, timeline = self.timeline, metrics = self.metrics
        try input.installAudioTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
            let began = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
            var budget: UInt64?
            defer { metrics.callback.record(start: began, end: AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()), budget: budget) }
            guard time.isHostTimeValid, let start = timeline.seconds(atHostNanoseconds: AudioConvertHostTimeToNanos(time.hostTime)) else {
                _ = metrics.invalidTimestamp.wrappingAdd(1, ordering: .relaxed); return
            }
            let bytes: Data? = buffer.withUnsafeAudioBufferList { list in
                // VoiceProcessingIO can expose the processed voice on multiple
                // channels. Save one channel to keep the microphone track mono.
                guard list.pointee.mNumberBuffers > 0, buffer.frameLength > 0,
                      buffer.frameLength <= Int(buffer.format.sampleRate * 2) else { return nil }
                let audio = list.pointee.mBuffers
                let stride = Int(audio.mNumberChannels)
                let byteCount = buffer.frameLength * MemoryLayout<Float>.size
                guard stride > 0, Int(audio.mDataByteSize) >= byteCount * stride,
                      let source = audio.mData else { return nil }
                if stride == 1 { return Data(bytes: source, count: byteCount) }
                var mono = Data(count: byteCount)
                mono.withUnsafeMutableBytes { destination in
                    let sampleBytes = MemoryLayout<Float>.size
                    for frame in 0..<buffer.frameLength {
                        destination.baseAddress!.advanced(by: frame * sampleBytes)
                            .copyMemory(from: source.advanced(by: frame * stride * sampleBytes), byteCount: sampleBytes)
                    }
                }
                return mono
            }
            guard let bytes else {
                _ = metrics.invalidFormat.wrappingAdd(1, ordering: .relaxed); return
            }
            let block = RecordingAudioBlock(sourceID: sourceID, start: start, sampleRate: buffer.format.sampleRate, channels: 1, samples: bytes)
            if block.isValid {
                budget = UInt64(Double(block.frameCount) / block.sampleRate * 1_000_000_000)
                metrics.level.record(block, at: began)
            }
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
        do { try engine.start() } catch { input.removeTap(onBus: 0); engine.stop(); throw error }
        let tracker = interruptionTracker
        voiceObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in tracker.interrupted() }
        voiceEngine = engine
    }

    private nonisolated func removeObservers() {
        events?.invalidate()
        events = nil
    }

    /// Waits for already-enqueued sample callbacks before returning; callers may
    /// then finish the ingress with a stop timestamp from the shared host clock.
    func stop() async {
        await withCheckedContinuation { continuation in
            controlQueue.async {
                self.removeObservers()
                if let observer = self.voiceObserver { NotificationCenter.default.removeObserver(observer); self.voiceObserver = nil }
                if let engine = self.voiceEngine {
                    engine.inputNode.removeTap(onBus: 0)
                    engine.stop()
                    self.voiceEngine = nil
                }
                self.session?.stopRunning()
                let retainedReceiver = self.receiver
                self.sampleQueue.async {
                    withExtendedLifetime(retainedReceiver) {}
                    self.controlQueue.async {
                        self.session = nil
                        self.receiver = nil
                        continuation.resume()
                    }
                }
            }
        }
    }
}
