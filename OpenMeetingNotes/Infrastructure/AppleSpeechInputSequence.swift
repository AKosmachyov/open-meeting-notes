import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Pulls bounded buffers from one source, retaining original recording times.
/// Separate sources require separate analyzers because their audio may overlap.
nonisolated struct AppleSpeechInputSequence: AsyncSequence, Sendable {
    typealias Element = AnalyzerInput
    struct Chunk: Sendable {
        let url: URL
        let originalRange: AudioRange
        let clippedRange: AudioRange
    }
    let reader: Reader
    func makeAsyncIterator() -> Iterator { Iterator(reader: reader) }
    struct Iterator: AsyncIteratorProtocol {
        let reader: Reader
        mutating func next() async throws -> AnalyzerInput? {
            try await reader.next()
        }
    }

    actor Reader {
        enum InputError: Error {
            case invalidChunk, unreadableAudio, invalidFormat
        }
        let chunks: [Chunk]
        let converter: AnalyzerInputConverter
        private var index = 0
        private var file: AVAudioFile?
        private var fileEndFrame: AVAudioFramePosition = 0
        private var sourceStart: Double = 0
        private var queue: [AnalyzerInput] = []
        private var flushed = false

        init(chunks: [Chunk], format: AVAudioFormat) throws {
            // AnalyzerInput traps rather than throwing on Float32 output.
            guard format.commonFormat == .pcmFormatInt16,
                format.channelCount == 1,
                format.sampleRate.isFinite, format.sampleRate > 0
            else { throw InputError.invalidFormat }
            var previousEnd = 0.0
            for chunk in chunks {
                let original = chunk.originalRange
                let clipped = chunk.clippedRange
                guard original.start.isFinite, original.end.isFinite,
                    clipped.start.isFinite, clipped.end.isFinite,
                    original.start >= 0, original.end > original.start,
                    clipped.start >= original.start,
                    clipped.end <= original.end,
                    clipped.end > clipped.start, clipped.start >= previousEnd
                else { throw InputError.invalidChunk }
                previousEnd = clipped.end
            }
            self.chunks = chunks
            self.converter = AnalyzerInputConverter(analyzerFormat: format)
        }

        func next() throws -> AnalyzerInput? {
            try Task.checkCancellation()
            while queue.isEmpty {
                if file == nil {
                    guard index < chunks.count else {
                        if flushed { return nil }
                        flushed = true
                        queue = try converter.flush()
                        if queue.isEmpty { return nil }
                        break
                    }
                    let chunk = chunks[index]
                    guard chunk.originalRange.start.isFinite,
                        chunk.originalRange.end.isFinite,
                        chunk.clippedRange.start >= chunk.originalRange.start,
                        chunk.clippedRange.end <= chunk.originalRange.end,
                        chunk.clippedRange.end > chunk.clippedRange.start
                    else { throw InputError.invalidChunk }
                    let opened = try AVAudioFile(
                        forReading: chunk.url,
                        commonFormat: .pcmFormatFloat32,
                        interleaved: false
                    )
                    let rate = opened.processingFormat.sampleRate
                    guard rate.isFinite, rate > 0 else {
                        throw InputError.unreadableAudio
                    }
                    let first = AVAudioFramePosition(
                        ((chunk.clippedRange.start - chunk.originalRange.start)
                            * rate).rounded()
                    )
                    let end = AVAudioFramePosition(
                        ((chunk.clippedRange.end - chunk.originalRange.start)
                            * rate).rounded()
                    )
                    guard first >= 0, end > first, end <= opened.length else {
                        throw InputError.unreadableAudio
                    }
                    opened.framePosition = first
                    sourceStart = chunk.originalRange.start
                    fileEndFrame = end
                    file = opened
                }
                guard let current = file else { continue }
                if current.framePosition >= fileEndFrame {
                    file = nil
                    index += 1
                    continue
                }
                let rate = current.processingFormat.sampleRate
                let firstFrame = current.framePosition
                let count = AVAudioFrameCount(
                    Swift.min(
                        fileEndFrame - firstFrame,
                        AVAudioFramePosition(rate)
                    )
                )
                guard
                    let buffer = AVAudioPCMBuffer(
                        pcmFormat: current.processingFormat,
                        frameCapacity: count
                    )
                else { throw InputError.unreadableAudio }
                try current.read(into: buffer, frameCount: count)
                // Some decoders return a partial buffer before EOF even when
                // more frames remain; keep reading rather than losing the tail.
                guard buffer.frameLength > 0 else {
                    throw InputError.unreadableAudio
                }
                let absolute = sourceStart + Double(firstFrame) / rate
                let timestamp = AVAudioTime(
                    sampleTime: AVAudioFramePosition(
                        (absolute * rate).rounded()
                    ),
                    atRate: rate
                )
                queue = try converter.convert(buffer, at: timestamp)
            }
            return queue.removeFirst()
        }
    }
}
