import AudioToolbox
import Foundation

struct MacRecordingClock: RecordingMonotonicClock {
    nonisolated func nowNanoseconds() -> UInt64 { AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) }
}

struct MicrophoneTrackSource: RecordingCaptureSource {
    let capture: MicrophoneRecordingCapture
    let deviceID: String
    func start() async throws { try await capture.start(deviceID: deviceID) }
    func stop() async throws { await capture.stop() }
    func diagnostics() async -> RecordingCaptureDiagnostics {
        let report = capture.report()
        return RecordingCaptureDiagnostics(writerDroppedBlocks: report.droppedBlocks,
            invalidTimestampBlocks: report.invalidTimestampBlocks, invalidFormatBlocks: report.invalidFormatBlocks,
            writerClosedBlocks: report.writerClosedBlocks, consumerDroppedBlocks: report.consumerDroppedBlocks,
            consumerClosedBlocks: report.consumerClosedBlocks, consumerInvalidBlocks: report.consumerInvalidBlocks,
            sourceInterruptions: report.sourceInterruptions, sourceRuntimeErrors: report.sourceRuntimeErrors,
            sourceFailureStart: report.sourceFailureStart,
            callbackCount: report.callback.callbacks, maxCallbackNanoseconds: report.callback.maxNanoseconds,
            callbackDeadlineOverruns: report.callback.deadlineOverruns, level: report.level, receivedAudio: report.receivedAudio)
    }
}

struct ApplicationAudioTrackSource: RecordingCaptureSource {
    let capture: ProcessAudioRecordingCapture
    let processObjectIDs: [UInt32]?
    func start() async throws { try await capture.start(processObjectIDs: processObjectIDs) }
    func stop() async throws { try await capture.stop() }
    func diagnostics() async -> RecordingCaptureDiagnostics {
        let report = capture.report()
        return RecordingCaptureDiagnostics(writerDroppedBlocks: report.droppedBlocks,
            invalidTimestampBlocks: report.invalidTimestampBlocks, invalidFormatBlocks: report.invalidFormatBlocks,
            writerClosedBlocks: report.writerClosedBlocks, consumerDroppedBlocks: report.consumerDroppedBlocks,
            consumerClosedBlocks: report.consumerClosedBlocks, consumerInvalidBlocks: report.consumerInvalidBlocks,
            sourceSelectionChanged: report.sourceSelectionChanged, sourceMonitoringUnavailable: report.sourceMonitoringUnavailable,
            sourceSuppressedBlocks: report.sourceSuppressedBlocks,
            sourceFailureStart: report.sourceFailureStart,
            callbackCount: report.callback.callbacks, maxCallbackNanoseconds: report.callback.maxNanoseconds,
            callbackDeadlineOverruns: report.callback.deadlineOverruns, level: report.level, receivedAudio: report.receivedAudio)
    }
}
