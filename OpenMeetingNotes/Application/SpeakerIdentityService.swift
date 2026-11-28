import Foundation

/// Identity evidence is opt-in and local. A suggestion is never itself a
/// correction or an enrollment; both require a separate explicit user action.
@MainActor final class SpeakerIdentityService {
    private let meetings: any MeetingRepository & MeetingSeriesStore
    private let profiles: any SpeakerEnrollmentStore
    private let registry: SpeakerIdentityWorkRegistry
    private let engine: any SpeakerFileEmbedding
    init(meetings: any MeetingRepository & MeetingSeriesStore, profiles: any SpeakerEnrollmentStore,
         registry: SpeakerIdentityWorkRegistry, engine: any SpeakerFileEmbedding) {
        self.meetings = meetings; self.profiles = profiles; self.registry = registry; self.engine = engine
    }
    func enroll(meetingID: UUID, speakerID: UUID, participantID: UUID) async throws {
        let token = try await registry.begin(meetingID: meetingID)
        do {
            let context = try await loadContext(meetingID: meetingID, speakerID: speakerID, requireCorrection: true)
            try await registry.attach(seriesID: context.series.id, token: token)
            guard context.correction.labels.first(where: { $0.id == speakerID })?.confirmedParticipantID == participantID,
                  context.series.participants.contains(where: { $0.id == participantID }) else { throw SpeakerIdentityError.invalidEnrollment }
            let sample = try SpeakerVoiceSamplePlanner.sample(meeting: context.meeting, diarization: context.diarization, corrections: context.correction, speakerID: speakerID)
            let vector = try await engine.embed(sample: sample)
            let latest = try await loadContext(meetingID: meetingID, speakerID: speakerID, requireCorrection: true)
            guard latest.correction.id == context.correction.id, latest.diarization.id == context.diarization.id,
                  latest.correction.labels.first(where: { $0.id == speakerID })?.confirmedParticipantID == participantID,
                  latest.series.participants.contains(where: { $0.id == participantID }) else { throw SpeakerIdentityError.staleInput }
            try await profiles.enroll(.init(id: UUID(), seriesID: context.series.id, participantID: participantID,
                meetingID: meetingID, diarizationRevisionID: context.diarization.id, correctionRevisionID: context.correction.id,
                speakerID: speakerID, sourceID: sample.sourceID, originalRange: sample.sampleRange,
                space: engine.space, vector: vector, createdAt: .now))
            await registry.end(meetingID: meetingID, token: token)
        } catch { await registry.end(meetingID: meetingID, token: token); throw error }
    }
    func suggestions(meetingID: UUID, speakerID: UUID) async throws -> [SpeakerSuggestion] {
        let token = try await registry.begin(meetingID: meetingID)
        do {
            let context = try await loadContext(meetingID: meetingID, speakerID: speakerID, requireCorrection: false)
            try await registry.attach(seriesID: context.series.id, token: token)
            let sample = try SpeakerVoiceSamplePlanner.sample(meeting: context.meeting, diarization: context.diarization, corrections: context.correction, speakerID: speakerID)
            let vector = try await engine.embed(sample: sample)
            let latest = try await loadContext(meetingID: meetingID, speakerID: speakerID, requireCorrection: false)
            guard latest.diarization.id == context.diarization.id, latest.savedCorrectionID == context.savedCorrectionID,
                  latest.meeting.audioSelection?.id == context.meeting.audioSelection?.id else { throw SpeakerIdentityError.staleInput }
            let meetingsByID = Dictionary(uniqueKeysWithValues: try await meetings.list().map { ($0.id, $0) })
            let validParticipants = Set(latest.series.participants.map(\.id))
            let entries = try await profiles.enrollments(seriesID: latest.series.id).filter { item in
                guard validParticipants.contains(item.participantID), let meeting = meetingsByID[item.meetingID],
                      meeting.seriesID == item.seriesID, let diarization = meeting.diarizationRevisions?.last,
                      diarization.id == item.diarizationRevisionID, diarization.sourceAudioRevisionID == meeting.audioRevisionID,
                      let enrollmentCorrection = meeting.speakerCorrections?.first(where: { $0.id == item.correctionRevisionID && $0.diarizationRevisionID == diarization.id }),
                      let correction = meeting.speakerCorrections?.last(where: { $0.diarizationRevisionID == item.diarizationRevisionID }),
                      enrollmentCorrection.transcriptRevisionID == correction.transcriptRevisionID,
                      enrollmentCorrection.audioSelectionRevisionID == correction.audioSelectionRevisionID,
                      correction.transcriptRevisionID == meeting.transcriptRevisions.last?.id,
                      correction.audioSelectionRevisionID == meeting.audioSelection?.id,
                      correction.labels.contains(where: { $0.id == item.speakerID && $0.confirmedParticipantID == item.participantID }),
                      let sample = try? SpeakerVoiceSamplePlanner.sample(meeting: meeting, diarization: diarization, corrections: correction, speakerID: item.speakerID),
                      sample.sourceID == item.sourceID, sample.sampleRange == item.originalRange else { return false }
                return true
            }
            let result = try SpeakerIdentityMatching.suggestions(vector: vector, space: engine.space, seriesID: latest.series.id,
                                                                 excludingMeetingID: meetingID, enrollments: entries)
            await registry.end(meetingID: meetingID, token: token)
            return result
        } catch { await registry.end(meetingID: meetingID, token: token); throw error }
    }
    private struct Context {
        let meeting: Meeting
        let series: MeetingSeries
        let diarization: DiarizationRevision
        let correction: SpeakerCorrectionRevision
        let savedCorrectionID: UUID?
    }
    private func loadContext(meetingID: UUID, speakerID: UUID, requireCorrection: Bool) async throws -> Context {
        guard let meeting = try await meetings.list().first(where: { $0.id == meetingID }), let seriesID = meeting.seriesID,
              let series = try await meetings.listSeries().first(where: { $0.id == seriesID }),
              let diarization = meeting.diarizationRevisions?.last, diarization.sourceAudioRevisionID == meeting.audioRevisionID else { throw SpeakerIdentityError.staleInput }
        let saved = meeting.speakerCorrections?.last { $0.diarizationRevisionID == diarization.id }
        guard !requireCorrection || saved != nil,
              saved == nil || (saved?.transcriptRevisionID == meeting.transcriptRevisions.last?.id && saved?.audioSelectionRevisionID == meeting.audioSelection?.id) else { throw SpeakerIdentityError.staleInput }
        let correction = saved ?? SpeakerCorrectionPolicy.initial(diarization, transcriptID: meeting.transcriptRevisions.last?.id)
        guard correction.labels.contains(where: { $0.id == speakerID }) else { throw SpeakerIdentityError.staleInput }
        return Context(meeting: meeting, series: series, diarization: diarization, correction: correction, savedCorrectionID: saved?.id)
    }
}
