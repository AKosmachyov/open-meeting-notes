import Foundation

@MainActor final class FakePlayback: AudioPlaybackTransport {
    var position = 0.0
    var duration = 0.0
    var unavailableChunkCount = 0
    var isPlaying = false
    var rate = 1.0
    var volumeBoost = 1.0
    var stops = 0
    var previews: [AudioRange] = []
    func prepare(plan: PlaybackPlan) async throws { duration = plan.timeline.duration }
    func play() throws { isPlaying = true }
    func preview(range: AudioRange) throws { previews.append(range); position = range.start; isPlaying = true }
    func pause() { isPlaying = false }
    func setRate(_ rate: Double) throws { self.rate = rate }
    func setVolumeBoost(_ value: Double) throws { volumeBoost = value }
    func seek(to position: Double) throws {
        guard position.isFinite, (0...duration).contains(position) else { throw ProcessingError.invalidProgress }
        self.position = position
        if position == duration { isPlaying = false }
    }
    func stop() { stops += 1; isPlaying = false; position = 0; duration = 0 }
}

@main struct PlaybackModelCheck {
    @MainActor static func main() async throws {
        let source = UUID()
        let chunk = AudioChunk(id: UUID(), relativePath: "fixture.caf", originalRange: AudioRange(start: 0, end: 12))
        let audioID = UUID()
        let meeting = Meeting(id: UUID(), title: "Fixture", createdAt: .now, audio: [AudioSource(id: source, kind: "microphone", chunks: [chunk])], audioRevisionID: audioID, activeRange: .init(start: 2, end: 10))
        let transport = FakePlayback(), model = PlaybackModel(transport: transport)
        await model.select(sourceID: source, meeting: meeting)
        precondition(model.state == .ready && model.duration == 8)
        let revision = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "fixture")
        let timed = TimedTranscriptSegment(id: UUID(), text: "word", originalRange: .init(start: 4, end: 5), language: nil, sourceID: source)
        precondition(model.seekTarget(for: timed, revision: revision, meeting: meeting) == 2)
        let uncertain = TimedTranscriptSegment(id: UUID(), text: "word", originalRange: .init(start: 4, end: 5), language: nil, sourceID: source, isTimingUncertain: true)
        precondition(model.seekTarget(for: uncertain, revision: revision, meeting: meeting) == 2)
        let untimed = TimedTranscriptSegment(id: UUID(), text: "Hello, brave world!", originalRange: nil, language: nil, sourceID: source)
        let liveSegment = TimedTranscriptSegment(id: UUID(), text: "hello brave world", originalRange: .init(start: 4, end: 5), language: nil, sourceID: source)
        let live = LiveTranscriptRecord(sourceAudioRevisionID: audioID, segments: [liveSegment], gaps: [])
        let recovered = LiveTranscriptTiming.resolved(untimed, revisionID: audioID, live: live)
        precondition(model.seekTarget(for: recovered, revision: revision, meeting: meeting) == 2)
        precondition(TranscriptTimingRecovery.resolved(untimed, revision: revision, audioRevisionID: UUID(), live: live).originalRange == nil,
                     "Live text from an older audio revision must not supply a current timestamp")
        precondition(TranscriptTimingRecovery.resolved(untimed, revision: revision, audioRevisionID: nil, live: live).originalRange == nil)
        precondition(LiveTranscriptTiming.resolved(untimed, revisionID: UUID(), live: live).originalRange == nil)
        let ambiguous = LiveTranscriptRecord(sourceAudioRevisionID: audioID, segments: [liveSegment, liveSegment], gaps: [])
        precondition(LiveTranscriptTiming.resolved(untimed, revisionID: audioID, live: ambiguous).originalRange == nil)
        let short = TimedTranscriptSegment(id: UUID(), text: "brave world", originalRange: nil, language: nil, sourceID: source)
        precondition(LiveTranscriptTiming.resolved(short, revisionID: audioID, live: live).originalRange == nil)
        let longRow = TimedTranscriptSegment(id: UUID(), text: "five distinct words in this sentence", originalRange: nil, language: nil, sourceID: source)
        let containing = TimedTranscriptSegment(id: UUID(), text: "earlier speech five distinct words in this sentence later", originalRange: .init(start: 4, end: 7), language: nil, sourceID: source)
        let partialLive = LiveTranscriptRecord(sourceAudioRevisionID: audioID, segments: [containing], gaps: [])
        let partial = LiveTranscriptTiming.resolved(longRow, revisionID: audioID, live: partialLive)
        precondition(partial.originalRange == containing.originalRange && partial.isTimingUncertain == true)
        let broad = TimedTranscriptSegment(id: UUID(), text: containing.text, originalRange: .init(start: 4, end: 100), language: nil, sourceID: source)
        precondition(LiveTranscriptTiming.resolved(longRow, revisionID: audioID, live: .init(sourceAudioRevisionID: audioID, segments: [broad], gaps: [])).originalRange == nil)
        let duplicate = TimedTranscriptSegment(id: UUID(), text: "five distinct words in this sentence five distinct words in this sentence", originalRange: .init(start: 4, end: 7), language: nil, sourceID: source)
        precondition(LiveTranscriptTiming.resolved(longRow, revisionID: audioID, live: .init(sourceAudioRevisionID: audioID, segments: [duplicate], gaps: [])).originalRange == nil)
        let otherSource = UUID()
        let otherSpeech = TimedTranscriptSegment(id: UUID(), text: "the team reviewed the final onboarding plan for next week today", originalRange: nil, language: "en", sourceID: otherSource)
        let timedSpeech = TimedTranscriptSegment(id: UUID(), text: "earlier the team reviewed the final onboarding plan for next week today then more", originalRange: .init(start: 4, end: 7), language: "en", sourceID: source)
        var pairedRevision = revision
        pairedRevision.segments = [otherSpeech, timedSpeech]
        let crossSource = TranscriptTimingRecovery.resolved(otherSpeech, revision: pairedRevision, audioRevisionID: audioID, live: nil)
        precondition(crossSource.originalRange == timedSpeech.originalRange && crossSource.isTimingUncertain == true)
        let russianAudio = TimedTranscriptSegment(id: UUID(), text: "С учета снять другая фраза инвойс то есть ни разу в жизни", originalRange: nil, language: "ru", sourceID: otherSource)
        let russianMic = TimedTranscriptSegment(id: UUID(), text: "Инвойс то есть ни разу в жизни не смог", originalRange: .init(start: 300, end: 324), language: "ru-RU", sourceID: source)
        pairedRevision.segments = [russianAudio, russianMic]
        let recoveredRussian = TranscriptTimingRecovery.resolved(russianAudio, revision: pairedRevision, audioRevisionID: audioID, live: nil)
        precondition(recoveredRussian.originalRange == russianMic.originalRange && recoveredRussian.isTimingUncertain == true)
        let filler = TimedTranscriptSegment(id: UUID(), text: "да ну и то что да ну и то что", originalRange: nil, language: "ru", sourceID: otherSource)
        let timedFiller = TimedTranscriptSegment(id: UUID(), text: filler.text, originalRange: .init(start: 10, end: 12), language: "ru", sourceID: source)
        pairedRevision.segments = [filler, timedFiller]
        precondition(TranscriptTimingRecovery.resolved(filler, revision: pairedRevision, audioRevisionID: audioID, live: nil).originalRange == nil)
        pairedRevision.segments = [otherSpeech, timedSpeech]
        precondition(model.seekTarget(for: crossSource, revision: pairedRevision, meeting: meeting) == 2)
        precondition(TranscriptTimingRecovery.resolved(otherSpeech, revision: pairedRevision, audioRevisionID: UUID(), live: nil).originalRange == nil)
        let regionalSpeech = TimedTranscriptSegment(id: UUID(), text: otherSpeech.text, originalRange: nil, language: "en-US", sourceID: otherSource)
        precondition(TranscriptTimingRecovery.resolved(regionalSpeech, revision: pairedRevision, audioRevisionID: audioID, live: nil).originalRange == timedSpeech.originalRange)
        let duplicateSpeech = TimedTranscriptSegment(id: UUID(), text: timedSpeech.text, originalRange: .init(start: 8, end: 9), language: "en", sourceID: source)
        pairedRevision.segments = [otherSpeech, timedSpeech, duplicateSpeech]
        precondition(TranscriptTimingRecovery.resolved(otherSpeech, revision: pairedRevision, audioRevisionID: audioID, live: nil).originalRange == nil)
        let sameSource = TimedTranscriptSegment(id: UUID(), text: timedSpeech.text, originalRange: .init(start: 4, end: 7), language: "en", sourceID: otherSource)
        pairedRevision.segments = [otherSpeech, sameSource]
        precondition(TranscriptTimingRecovery.resolved(otherSpeech, revision: pairedRevision, audioRevisionID: audioID, live: nil).originalRange == nil)
        let currentUntimed = TimedTranscriptSegment(id: UUID(), text: "Hello, brave world!", originalRange: nil, language: nil, sourceID: source)
        var currentVersion = revision
        currentVersion.segments = [currentUntimed]
        var earlierVersion = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "hello brave world")
        earlierVersion.segments = [liveSegment]
        precondition(TranscriptTimingRecovery.resolved(currentUntimed, revision: currentVersion, audioRevisionID: audioID, live: ambiguous, otherRevisions: [earlierVersion]).originalRange == nil)
        let fromVersion = TranscriptTimingRecovery.resolved(currentUntimed, revision: currentVersion, audioRevisionID: audioID, live: nil, otherRevisions: [earlierVersion])
        precondition(fromVersion.originalRange == liveSegment.originalRange && fromVersion.text == currentUntimed.text && fromVersion.id == currentUntimed.id)
        let longUntimed = TimedTranscriptSegment(id: UUID(), text: "we reviewed the project launch schedule today and later discussed another item", originalRange: nil, language: "en", sourceID: source)
        let shortTimed = TimedTranscriptSegment(id: UUID(), text: "we reviewed the project launch schedule today", originalRange: .init(start: 4, end: 6), language: "en-US", sourceID: source)
        var oldLongVersion = revision; oldLongVersion.segments = [longUntimed]
        var newShortVersion = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: shortTimed.text)
        newShortVersion.segments = [shortTimed]
        let aligned = TranscriptTimingRecovery.resolved(longUntimed, revision: oldLongVersion, audioRevisionID: audioID, live: nil, otherRevisions: [newShortVersion])
        precondition(aligned.originalRange == shortTimed.originalRange && aligned.text == longUntimed.text && aligned.isTimingUncertain == true)
        let repeatedShort = TimedTranscriptSegment(id: UUID(), text: shortTimed.text, originalRange: .init(start: 8, end: 9), language: "en", sourceID: source)
        newShortVersion.segments = [shortTimed, repeatedShort]
        precondition(TranscriptTimingRecovery.resolved(longUntimed, revision: oldLongVersion, audioRevisionID: audioID, live: nil, otherRevisions: [newShortVersion]).originalRange == nil)
        precondition(model.seekTarget(for: fromVersion, revision: currentVersion, meeting: meeting) == 2)
        let competing = TimedTranscriptSegment(id: UUID(), text: liveSegment.text, originalRange: .init(start: 8, end: 9), language: nil, sourceID: source)
        var conflictingVersion = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: competing.text)
        conflictingVersion.segments = [competing]
        precondition(TranscriptTimingRecovery.resolved(currentUntimed, revision: currentVersion, audioRevisionID: audioID, live: nil, otherRevisions: [earlierVersion, conflictingVersion]).originalRange == nil)
        var ambiguousVersion = TranscriptRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: liveSegment.text)
        ambiguousVersion.segments = [liveSegment, competing]
        precondition(TranscriptTimingRecovery.resolved(currentUntimed, revision: currentVersion, audioRevisionID: audioID, live: nil, otherRevisions: [earlierVersion, ambiguousVersion]).originalRange == nil)
        let englishRow = TimedTranscriptSegment(id: UUID(), text: "hello brave world", originalRange: nil, language: "en-US", sourceID: source)
        let russianRow = TimedTranscriptSegment(id: UUID(), text: "hello brave world", originalRange: .init(start: 4, end: 5), language: "ru", sourceID: source)
        precondition(LiveTranscriptTiming.resolved(englishRow, revisionID: audioID, live: .init(sourceAudioRevisionID: audioID, segments: [russianRow], gaps: [])).originalRange == nil)
        var staleVersion = earlierVersion
        staleVersion.sourceAudioRevisionID = UUID()
        precondition(TranscriptTimingRecovery.resolved(currentUntimed, revision: currentVersion, audioRevisionID: audioID, live: nil, otherRevisions: [staleVersion]).originalRange == nil)
        let clipped = TimedTranscriptSegment(id: UUID(), text: "word", originalRange: .init(start: 1, end: 3), language: nil, sourceID: source)
        precondition(model.seekTarget(for: clipped, revision: revision, meeting: meeting) == 0, "A row spanning the trim start should seek to its first audible point")
        let beforeTrim = TimedTranscriptSegment(id: UUID(), text: "before", originalRange: .init(start: 0, end: 2), language: nil, sourceID: source)
        let afterTrim = TimedTranscriptSegment(id: UUID(), text: "after", originalRange: .init(start: 10, end: 11), language: nil, sourceID: source)
        precondition(model.seekTarget(for: beforeTrim, revision: revision, meeting: meeting) == nil)
        precondition(model.seekTarget(for: afterTrim, revision: revision, meeting: meeting) == nil)
        model.setRate(1.5); precondition(model.rate == 1.5)
        model.toggle()
        precondition(model.isPlaying)
        model.seek(7)
        precondition(model.position == 7 && model.isPlaying)
        model.setVolumeBoost(2)
        model.setRate(1.25)
        precondition(model.position == 7 && model.isPlaying && model.volumeBoost == 2 && model.rate == 1.25)
        model.setVolumeBoost(.nan)
        model.setVolumeBoost(2.01)
        precondition(model.volumeBoost == 2)
        model.resetPlaybackSettings()
        precondition(model.position == 7 && model.isPlaying && model.volumeBoost == 1 && model.rate == 1)
        model.setRate(1.5)
        model.setVolumeBoost(1.5)
        model.toggle()
        precondition(!model.isPlaying && model.position == 7)
        model.seek(8)
        model.setVolumeBoost(0)
        precondition(model.position == 8 && !model.isPlaying && model.volumeBoost == 0)
        model.setVolumeBoost(1.5)
        await model.select(sourceID: source, meeting: meeting)
        precondition(model.position == 0 && transport.stops >= 2 && !model.isPlaying)
        precondition(model.rate == 1.5 && model.volumeBoost == 1.5, "Reloading the same meeting must retain session settings")
        model.toggle()
        model.previewTrim(start: 1, end: 7, isStart: true)
        precondition(transport.previews.last == AudioRange(start: 1, end: 1.5) && model.isPlaying)
        model.previewTrim(start: 2, end: 7, isStart: true)
        model.previewTrim(start: 3, end: 7, isStart: true)
        precondition(transport.previews.count == 1, "Rapid moves must not queue individual snippets")
        try? await Task.sleep(for: .milliseconds(220))
        precondition(transport.previews.count == 2 && transport.previews.last == AudioRange(start: 3, end: 3.5))
        model.previewTrim(start: 3, end: 6, isStart: false)
        model.previewTrim(start: 3, end: 5, isStart: false, finished: true)
        precondition(transport.previews.last == AudioRange(start: 4.5, end: 5), "Release must preview the final end immediately")
        let releasedCount = transport.previews.count
        try? await Task.sleep(for: .milliseconds(220))
        precondition(transport.previews.count == releasedCount, "Release must discard the pending older position")
        transport.position = 5; transport.isPlaying = false
        try? await Task.sleep(for: .milliseconds(120))
        precondition(!model.isPlaying && model.position == 5 && model.rate == 1.5)
        model.previewTrim(start: 4, end: 4.1, isStart: false, finished: true)
        precondition(transport.previews.last == AudioRange(start: 4, end: 4.1))
        model.previewTrim(start: -1, end: 9, isStart: true, finished: true)
        precondition(transport.previews.last == AudioRange(start: 0, end: 0.5))
        model.previewTrim(start: 0, end: 9, isStart: false, finished: true)
        precondition(transport.previews.last == AudioRange(start: 7.5, end: 8))
        model.previewTrim(start: 2, end: 7, isStart: true)
        model.cancelPreview()
        let cancelledCount = transport.previews.count
        try? await Task.sleep(for: .milliseconds(220))
        precondition(!model.isPlaying && transport.previews.count == cancelledCount)
        model.previewTrim(start: 1, end: 7, isStart: true)
        model.previewTrim(start: 2, end: 7, isStart: true)
        model.toggle()
        try? await Task.sleep(for: .milliseconds(220))
        precondition(model.isPlaying && transport.previews.count == cancelledCount + 1,
                     "Normal play must cancel pending previews and start ordinary playback")
        model.previewTrim(start: 1, end: 7, isStart: true)
        model.seek(6)
        precondition(model.position == 6 && !model.isPlaying)
        model.previewTrim(start: 1, end: 7, isStart: true)
        model.setRate(2)
        precondition(!model.isPlaying && model.rate == 2)
        model.previewTrim(start: 1, end: 7, isStart: true)
        model.previewTrim(start: 2, end: 7, isStart: true)
        await model.select(sourceID: source, meeting: meeting)
        let reloadedCount = transport.previews.count
        try? await Task.sleep(for: .milliseconds(220))
        precondition(!model.isPlaying && model.position == 0 && transport.previews.count == reloadedCount)
        model.previewTrim(start: 1, end: 7, isStart: true)
        model.previewTrim(start: 2, end: 7, isStart: true)
        model.stop()
        let stoppedCount = transport.previews.count
        try? await Task.sleep(for: .milliseconds(220))
        precondition(transport.previews.count == stoppedCount)
        precondition(model.state == .idle && !model.isPlaying)
        await model.select(sourceID: source, meeting: meeting)
        precondition(model.sampleRange(for: timed, revision: revision, meeting: meeting) == AudioRange(start: 2, end: 3))
        precondition(model.sampleRange(for: clipped, revision: revision, meeting: meeting) == AudioRange(start: 0, end: 1))
        precondition(model.sampleRange(for: beforeTrim, revision: revision, meeting: meeting) == nil)
        precondition(model.sampleRange(for: afterTrim, revision: revision, meeting: meeting) == nil)
        precondition(model.sampleRange(for: untimed, revision: revision, meeting: meeting) == nil)
        let longSample = TimedTranscriptSegment(id: UUID(), text: "long speech", originalRange: .init(start: 3, end: 12), language: nil, sourceID: source)
        precondition(model.sampleRange(for: longSample, revision: revision, meeting: meeting) == AudioRange(start: 1, end: 5))
        precondition(model.sampleRange(for: timed, revision: staleVersion, meeting: meeting) == nil)
        precondition(model.bestSample(in: [timed, untimed, longSample], revision: revision, meeting: meeting)?.id == longSample.id,
                     "A short first passage must not hide a longer speaker sample")
        precondition(model.bestSample(in: [beforeTrim, clipped, afterTrim], revision: revision, meeting: meeting)?.id == clipped.id)
        precondition(model.bestSample(in: [timed, longSample], revision: staleVersion, meeting: meeting) == nil)
        precondition(model.bestSample(in: [], revision: revision, meeting: meeting) == nil)
        model.previewSample(for: timed, revision: revision, meeting: meeting)
        precondition(transport.previews.last == AudioRange(start: 2, end: 3) && model.isPlaying)
        model.cancelPreview()
        precondition(!model.isPlaying)
        // Save and reopen a rename, then verify stable order, row identity and audio.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-speaker-rename-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalMeetingRepository(root: root)
        let firstSpeaker = TimedTranscriptSegment(id: timed.id, text: timed.text, originalRange: timed.originalRange,
            language: timed.language, sourceID: source, unverifiedSpeakerLabel: "Speaker 1")
        let secondSpeaker = TimedTranscriptSegment(id: longSample.id, text: longSample.text, originalRange: longSample.originalRange,
            language: longSample.language, sourceID: source, unverifiedSpeakerLabel: "Speaker 2")
        var namedRevision = revision
        namedRevision.segments = [firstSpeaker, secondSpeaker]
        var namedMeeting = meeting
        namedMeeting.transcriptRevisions = [namedRevision]
        try await store.save(namedMeeting)
        let speakers = TranscriptSpeakerIndex(revision: nil, audioID: audioID, corrections: nil, audio: meeting.audio)
        let beforeRename = speakers.speakerRows(in: namedRevision.segments!)
        precondition(beforeRename.map(\.label) == ["Speaker 1", "Speaker 2"])
        _ = try await store.editTranscript(meetingID: meeting.id, expectedRevisionID: namedRevision.id, edit: .segments([
            .init(segmentID: firstSpeaker.id, text: firstSpeaker.text, speakerLabel: "Сергей", updatesSpeakerLabel: true),
            .init(segmentID: secondSpeaker.id, text: secondSpeaker.text)
        ]))
        let reopened = LocalMeetingRepository(root: root)
        let renamedMeeting = try await reopened.list()[0]
        let renamedRevision = renamedMeeting.transcriptRevisions.last!
        let afterRename = speakers.speakerRows(in: renamedRevision.segments!)
        precondition(afterRename.map(\.label) == ["Сергей", "Speaker 2"], "Rename must preserve first-appearance order")
        precondition(afterRename.map(\.id) == beforeRename.map(\.id), "Rename must preserve row identity")
        let sample = model.bestSample(in: afterRename[0].segments, revision: renamedRevision, meeting: renamedMeeting)!
        model.previewSample(for: sample, revision: renamedRevision, meeting: renamedMeeting)
        precondition(transport.previews.last == AudioRange(start: 2, end: 3) && model.isPlaying)
        precondition(speakers.speakerRows(in: renamedRevision.segments!, hiddenIDs: [firstSpeaker.id]).map(\.label) == ["Speaker 2"])
        model.cancelPreview()
        model.stop()
        let anotherMeeting = Meeting(id: UUID(), title: "Other", createdAt: .now, audio: meeting.audio)
        await model.select(sourceID: source, meeting: anotherMeeting)
        precondition(model.rate == 1 && model.volumeBoost == 1, "A new meeting starts with default playback settings")
        let fresh = PlaybackModel(transport: FakePlayback())
        await fresh.select(sourceID: source, meeting: meeting)
        precondition(fresh.rate == 1 && fresh.volumeBoost == 1, "Reopening a meeting must not persist adjustments")
        print("Playback model checks passed")
    }
}
