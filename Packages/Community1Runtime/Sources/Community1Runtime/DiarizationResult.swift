import Foundation

/// Anonymous, recording-local speaker segments produced by Community-1.
public struct DiarizedSegment: Sendable {
    public let startTime: Float
    public let endTime: Float
    public let speakerId: Int
    public init(startTime: Float, endTime: Float, speakerId: Int) {
        self.startTime = startTime; self.endTime = endTime; self.speakerId = speakerId
    }
}
public struct DiarizationResult: Sendable {
    public let segments: [DiarizedSegment]
    public let numSpeakers: Int
    public let speakerEmbeddings: [[Float]]
    public init(segments: [DiarizedSegment], numSpeakers: Int, speakerEmbeddings: [[Float]]) {
        self.segments = segments; self.numSpeakers = numSpeakers; self.speakerEmbeddings = speakerEmbeddings
    }
}
