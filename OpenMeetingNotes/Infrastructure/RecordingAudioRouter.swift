import Foundation

/// Capture offers to the durable writer first. Processing receives a separate,
/// bounded stream only for blocks accepted by the writer. Neither offer awaits
/// model work; callers must surface the returned drop information.
struct RecordingAudioRouter: Sendable {
    struct Result: Sendable {
        let writer: RecordingWriterIngress.Offer
        let consumer: AudioConsumerHandoff.Offer?
    }
    let writer: RecordingWriterIngress
    let consumer: AudioConsumerHandoff?
    var speakerConsumer: AudioConsumerHandoff? = nil

    nonisolated func offer(_ block: RecordingAudioBlock) -> Result {
        let writerResult = writer.offer(block)
        guard case .accepted = writerResult else { return Result(writer: writerResult, consumer: nil) }
        let result = consumer?.offer(block)
        _ = speakerConsumer?.offer(block)
        return Result(writer: writerResult, consumer: result)
    }
}
