import Foundation

/// Builds fresh capture resources for each active segment of one meeting. The
/// resolver refreshes the selected application group at every explicit resume.
struct MacRecordingSegmentFactory: RecordingSessionSegmentFactory {
    enum FactoryError: Error { case sourceUnavailable, invalidTimeline }
    let root: URL
    let repository: LocalMeetingRepository
    let meetingID: UUID
    let revisionID: UUID
    let microphoneID: UUID
    let applicationID: UUID
    let microphoneDeviceID: String
    let resolveApplication: @Sendable () async throws -> [UInt32]?
    let clock: any RecordingMonotonicClock
    var live: LiveRecordingConfiguration? = nil
    var makeSpeakerAnalyzer: (@MainActor @Sendable () -> any LiveSpeakerAnalyzing)? = nil
    var speakerRegistry: LiveSessionRegistry? = nil
    var sourceSelection: RecordingSourceSelection? = nil
    var echoCancellation = true

    func makeSegment(activeOffset: Double, previousEnds: [UUID: Double]) async throws -> any RecordingSessionSegment {
        guard activeOffset.isFinite, activeOffset >= 0, microphoneID != applicationID,
              previousEnds.isEmpty || Set(previousEnds.keys) == Set([microphoneID, applicationID]),
              previousEnds.values.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= activeOffset }) else {
            throw FactoryError.invalidTimeline
        }
        let microphoneDevice = await sourceSelection?.get().microphone ?? microphoneDeviceID
        let ids = try await resolveApplication()
        if let ids, (ids.isEmpty || ids.contains(0) || Set(ids).count != ids.count) { throw FactoryError.sourceUnavailable }
        let timeline = RecordingHostTimeline(activeOffset: activeOffset)
        let microphoneWriter = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
            sourceID: microphoneID, sourceKind: "microphone", initialTime: previousEnds[microphoneID] ?? activeOffset,
            committer: repository)
        let applicationWriter = RecordingChunkWriter(root: root, meetingID: meetingID, revisionID: revisionID,
            sourceID: applicationID, sourceKind: "application", initialTime: previousEnds[applicationID] ?? activeOffset,
            committer: repository)
        let microphoneIngress = RecordingWriterIngress(writer: microphoneWriter, sourceID: microphoneID)
        let applicationIngress = RecordingWriterIngress(writer: applicationWriter, sourceID: applicationID,
                                                         cutoffOnSourceFailure: true)
        let speakers: [UUID: LiveSpeakerCoordinator]
        let speakerAnalyzer = makeSpeakerAnalyzer?()
        if let speakerAnalyzer {
            speakers = [microphoneID: LiveSpeakerCoordinator(sourceID: microphoneID, analyzer: speakerAnalyzer),
                        applicationID: LiveSpeakerCoordinator(sourceID: applicationID, analyzer: speakerAnalyzer)]
            await speakerRegistry?.addSpeakers(speakers)
        } else { speakers = [:] }
        let microphoneConsumer = live == nil ? nil : AudioConsumerHandoff(capacity: 32)
        let applicationConsumer = live == nil ? nil : AudioConsumerHandoff(capacity: 32)
        let microphone = MicrophoneRecordingCapture(sourceID: microphoneID, timeline: timeline,
            router: RecordingAudioRouter(writer: microphoneIngress, consumer: microphoneConsumer, speakerConsumer: speakers[microphoneID]?.input),
            echoCancellation: echoCancellation)
        let application = ProcessAudioRecordingCapture(sourceID: applicationID, timeline: timeline,
            router: RecordingAudioRouter(writer: applicationIngress, consumer: applicationConsumer, speakerConsumer: speakers[applicationID]?.input))
        let pipeline = RecordingPipeline(timeline: timeline, clock: clock,
            microphone: RecordingTrack(sourceID: microphoneID,
                source: MicrophoneTrackSource(capture: microphone, deviceID: microphoneDevice), ingress: microphoneIngress, consumer: microphoneConsumer),
            applicationAudio: RecordingTrack(sourceID: applicationID,
                source: ApplicationAudioTrackSource(capture: application, processObjectIDs: ids), ingress: applicationIngress, consumer: applicationConsumer))
        let segment: any RecordingSessionSegment = SpeakerRecordingSessionSegment(recording: PipelineRecordingSessionSegment(pipeline: pipeline, timeline: timeline, clock: clock), speakers: speakers, analyzer: speakerAnalyzer)
        guard let live, let microphoneConsumer, let applicationConsumer else { return segment }
        let request = LiveTranscriptionRequest(inputRevisionID: revisionID, options: live.options)
        let boards = [
            microphoneID: LiveSourceSwitchboard(input: microphoneConsumer, store: live.store, meetingID: meetingID,
                sourceID: microphoneID, request: request, startTime: activeOffset, nextGeneration: { await live.registry.nextGeneration() }),
            applicationID: LiveSourceSwitchboard(input: applicationConsumer, store: live.store, meetingID: meetingID,
                sourceID: applicationID, request: request, startTime: activeOffset, nextGeneration: { await live.registry.nextGeneration() })
        ]
        await live.registry.add(boards)
        let initial = await live.registry.currentEngine(fallback: live.transcriber)
        return SwitchableLiveRecordingSessionSegment(recording: segment, boards: boards, initial: initial)
    }
}


struct MeetingRecordingSessionJournal: RecordingSessionJournal {
    let repository: LocalMeetingRepository
    let meetingID: UUID
    let revisionID: UUID
    func persist(state: PersistedRecordingState, activeDuration: Double) async throws {
        try await repository.updateRecordingSession(meetingID: meetingID, revisionID: revisionID,
                                                    state: state, activeDuration: activeDuration)
    }
}
