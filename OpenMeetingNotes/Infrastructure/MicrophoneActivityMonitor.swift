import AVFoundation
import CoreMedia
import Foundation

/// Owns a short-lived AVCaptureSession for an explicit input-level check.
/// Raw samples stay on the capture queue and are never stored.
final class MicrophoneActivityMonitor: NSObject, MicrophoneActivityMonitoring, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum MonitorError: Error { case unavailable, configurationFailed }
    private let queue = DispatchQueue(label: "OpenMeetingNotes.microphone-monitor")
    nonisolated(unsafe) private var session: AVCaptureSession?
    nonisolated(unsafe) private var levelHandler: (@Sendable (Float) -> Void)?
    nonisolated(unsafe) private var lastUpdate = CFAbsoluteTimeGetCurrent()

    @MainActor func start(deviceID: String, onLevel: @escaping @Sendable (Float) -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    self.stopOnQueue()
                    guard let device = AVCaptureDevice(uniqueID: deviceID), device.isConnected else { throw MonitorError.unavailable }
                    let session = AVCaptureSession()
                    let input = try AVCaptureDeviceInput(device: device)
                    let output = AVCaptureAudioDataOutput()
                    output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM,
                                            AVLinearPCMBitDepthKey: 32,
                                            AVLinearPCMIsFloatKey: true,
                                            AVLinearPCMIsNonInterleaved: false]
                    guard session.canAddInput(input), session.canAddOutput(output) else { throw MonitorError.configurationFailed }
                    session.addInput(input)
                    session.addOutput(output)
                    self.levelHandler = onLevel
                    output.setSampleBufferDelegate(self, queue: self.queue)
                    self.session = session
                    session.startRunning()
                    guard session.isRunning else { self.stopOnQueue(); throw MonitorError.configurationFailed }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    @MainActor func stop() async {
        await withCheckedContinuation { continuation in
            queue.async { self.stopOnQueue(); continuation.resume() }
        }
    }

    nonisolated private func stopOnQueue() {
        levelHandler = nil
        session?.stopRunning()
        session = nil
    }

    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastUpdate >= 0.1, let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        lastUpdate = now
        let length = CMBlockBufferGetDataLength(block)
        guard length >= MemoryLayout<Float>.size else { return }
        var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
        let byteCount = samples.count * MemoryLayout<Float>.size
        let status = samples.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: bytes.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr, !samples.isEmpty else { return }
        let rms = sqrt(samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count))
        levelHandler?(min(1, rms.isFinite ? rms : 0))
    }
}
