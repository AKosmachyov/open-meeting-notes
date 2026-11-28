import Foundation

actor SavedVoiceFixtureEngine: SpeakerFileEmbedding {
    nonisolated let space = SpeakerEmbeddingSpace(modelID: "fixture", modelVersion: "1", runtimeVersion: "fixture", dimension: 2)
    private var calls = 0
    private var vectors: [String: [Float]] = [:]
    private var block = false
    private var fail = false
    private var waiter: CheckedContinuation<Void, Never>?
    func configure(path: String, vector: [Float]) { vectors[path] = vector }
    func holdNext() { block = true }
    func failNext() { fail = true }
    func isWaiting() -> Bool { waiter != nil }
    func release() { waiter?.resume(); waiter = nil }
    func count() -> Int { calls }
    func embed(sample: SpeakerVoiceSample) async throws -> [Float] {
        calls += 1
        if fail { fail = false; throw SpeakerIdentityError.unavailable }
        if block { block = false; await withCheckedContinuation { waiter = $0 } }
        return vectors[sample.relativePath] ?? [1, 0]
    }
}
@MainActor final class VoiceModelAvailability { var installed = true }

@main struct SavedVoiceServiceCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-saved-voices-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = LocalMeetingRepository(root: root), registry = SpeakerIdentityWorkRegistry()
        let engine = SavedVoiceFixtureEngine(), availability = VoiceModelAvailability()
        func service() -> SavedVoiceService {
            SavedVoiceService(repository: repository, registry: registry, engine: { availability.installed ? engine : nil })
        }
        let voices = service()
        func create(duration: Double = 6, overlap: Bool = false, seriesID: UUID? = nil) async throws -> Meeting {
            let id = UUID(), source = UUID(), audio = UUID(), speaker = UUID()
            let range = AudioRange(start: 0, end: duration)
            var turns = [SpeakerTurn(id: UUID(), sourceID: source, speakerID: speaker, originalRange: range)]
            if overlap { turns.append(.init(id: UUID(), sourceID: source, speakerID: UUID(), originalRange: range)) }
            let diarization = DiarizationRevision(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil,
                provenance: .init(modelID: "fixture", modelVersion: "1", runtimeVersion: "fixture"), turns: turns)
            let segment = TimedTranscriptSegment(id: UUID(), text: "Hello there", originalRange: range, language: nil,
                                                sourceID: source, unverifiedSpeakerLabel: "Speaker 1")
            let meeting = Meeting(id: id, title: "Voice fixture", createdAt: .now,
                audio: [.init(id: source, kind: "application", chunks: [.init(id: UUID(), relativePath: "\(id)/voice.wav", originalRange: range)])],
                audioRevisionID: audio, recordingSession: .init(state: .finished, activeDuration: duration),
                transcriptRevisions: [.init(id: UUID(), sourceAudioRevisionID: audio, originalRange: nil, text: segment.text, segments: [segment])],
                diarizationRevisions: [diarization], seriesID: seriesID)
            try await repository.save(meeting)
            return meeting
        }
        func load(_ id: UUID) async throws -> Meeting { try await repository.list().first { $0.id == id }! }
        func request(_ meeting: Meeting, _ name: String, separate: Bool = false, personID: UUID? = nil) -> SpeakerRenameRequest {
            .init(reference: TranscriptSpeakerIndex(meeting: meeting).reference(for: meeting.transcriptRevisions.last!.segments![0]),
                  audioRevisionID: meeting.audioRevisionID, transcriptRevisionID: meeting.transcriptRevisions.last?.id,
                  name: name, personID: personID, createSeparatePerson: separate)
        }
        func check(_ value: Bool, _ message: String) { precondition(value, message) }

        let enrollment = try await create()
        availability.installed = false
        let missing = try await voices.rename(meetingID: enrollment.id, request: request(enrollment, "Alex"))
        check(missing == .modelMissing, "Missing model must save only the name")
        var library = try await repository.savedPeopleLibrary()
        let alex = library.people[0]
        check(library.voices.isEmpty && library.people.count == 1, "Name-only save must not train")
        check(await engine.count() == 0, "Missing model must never invoke inference")
        let named = try await load(enrollment.id)
        check(TranscriptSpeakerIndex(meeting: named).label(for: named.transcriptRevisions.last!.segments![0]) == "Alex", "Manual name resolves")
        availability.installed = true
        await voices.processPending()
        check(try await repository.savedPeopleLibrary().voices.isEmpty, "Installing a model must not enroll old names")
        let status = try await voices.rename(meetingID: enrollment.id, request: request(named, "Alex"))
        check(status == .saved, "An explicit rename must learn a usable voice")
        library = try await repository.savedPeopleLibrary()
        check(library.people.count == 1 && library.voices.count == 1, "Reuse a unique existing name")
        let taughtSample = library.voices[0]
        availability.installed = false
        check(try await voices.rename(meetingID: enrollment.id, request: request(try await load(enrollment.id), "Alex")) == .modelMissing,
            "Re-saving a name can succeed without an installed model")
        check(try await repository.savedPeopleLibrary().voices == [taughtSample], "Missing replacement model must preserve the taught sample")
        availability.installed = true
        await engine.failNext()
        check(try await voices.rename(meetingID: enrollment.id, request: request(try await load(enrollment.id), "Alex")) == .failed,
            "A replacement inference failure is reported")
        check(try await repository.savedPeopleLibrary().voices == [taughtSample], "Failed replacement must preserve the taught sample")
        check(try SavedVoiceMatching.match(vector: [1, 0], space: engine.space, library: library)?.id == alex.id,
            "An explicitly taught sample can recognize re-detected speech from its own meeting")

        let short = try await create(duration: 1)
        check(try await voices.rename(meetingID: short.id, request: request(short, "Brief")) == .insufficientSpeech, "One second is not enough for enrollment")
        let overlapping = try await create(overlap: true)
        check(try await voices.rename(meetingID: overlapping.id, request: request(overlapping, "Overlap")) == .insufficientSpeech, "Overlapping voices cannot teach a person")

        let probe = try await create(seriesID: UUID())
        let unknown = try await create()
        await engine.configure(path: unknown.audio[0].chunks[0].relativePath, vector: [0, 1])
        await voices.processPending()
        let recognized = try await load(probe.id)
        let unknownResult = try await load(unknown.id)
        let currentKey = recognized.speakerRecognition!.key
        var oldKeyJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(currentKey)) as! [String: Any]
        oldKeyJSON.removeValue(forKey: "matchingVersion")
        let oldKey = try JSONDecoder().decode(SpeakerRecognitionKey.self, from: JSONSerialization.data(withJSONObject: oldKeyJSON))
        check(oldKey != currentKey && oldKey.matchesDisplayInput(recognized),
            "Old completed recognition is recomputed for the new policy while its display snapshot stays valid")
        check(recognized.speakerRecognition?.assignments.first?.personID == alex.id, "Recognize across unrelated meetings and series")
        check(unknownResult.speakerRecognition?.assignments.isEmpty == true, "An unknown voice remains anonymous")
        check(TranscriptSpeakerIndex(meeting: recognized).label(for: recognized.transcriptRevisions[0].segments![0]) == "Alex", "Transcript uses automatic match")
        let exported = try TranscriptExport.plain(meeting: recognized, revision: recognized.transcriptRevisions[0], live: nil)
        check(String(decoding: exported, as: UTF8.self).contains("Alex:"), "Plain export uses automatic names")
        let timeline = try ActiveAudioTimeline(originalDuration: 6, activeRange: nil)
        let vtt = try TranscriptExport.webVTT(meeting: recognized, revision: recognized.transcriptRevisions[0], timeline: timeline)
        check(String(decoding: vtt, as: UTF8.self).contains("<v Alex>"), "Timed export uses automatic names")
        check(try NoteValidation.request(meeting: recognized).segments[0].speaker == "Alex", "Notes input uses the same name")
        check(try await repository.savedPeopleLibrary().voices.count == 1, "Recognition must never self-train")
        let count = await engine.count()
        await voices.processPending()
        check(await engine.count() == count, "Completed keys must not repeat inference")

        // Correct a recognized speaker, then correct the training attribution again.
        check(try await voices.rename(meetingID: probe.id, request: request(recognized, "Sam")) == .saved, "A recognized speaker can be corrected")
        let corrected = try await load(probe.id)
        check(TranscriptSpeakerIndex(meeting: corrected).label(for: corrected.transcriptRevisions[0].segments![0]) == "Sam", "Explicit edits win")
        _ = try await voices.rename(meetingID: probe.id, request: request(corrected, "Alex", personID: alex.id))
        library = try await repository.savedPeopleLibrary()
        check(library.voices.filter { $0.meetingID == probe.id }.count == 1 && library.voices.first { $0.meetingID == probe.id }?.personID == alex.id, "Correction replaces the old training attribution")

        let duplicate = try await create()
        _ = try await voices.rename(meetingID: duplicate.id, request: request(duplicate, "Alex", separate: true))
        library = try await repository.savedPeopleLibrary()
        check(library.people.filter { $0.name == "Alex" }.count == 2, "Same-named people retain separate IDs")
        let duplicateTarget = try await create()
        do {
            _ = try await voices.rename(meetingID: duplicateTarget.id, request: request(duplicateTarget, "Alex"))
            preconditionFailure("Ambiguous name silently merged")
        } catch SpeakerIdentityError.ambiguousPerson { }
        check(try SavedVoiceMatching.match(vector: [1, 0], space: engine.space, library: library) == nil, "Close distinct people must remain ambiguous")
        let incompatible = SpeakerEmbeddingSpace(modelID: "fixture", modelVersion: "2", runtimeVersion: "fixture", dimension: 2)
        check(try SavedVoiceMatching.match(vector: [1, 0], space: incompatible, library: library) == nil, "Different model spaces never compare")

        // Restart recovery resumes a durable running work item without creating profiles.
        let resumed = try await create()
        let key = SpeakerRecognitionKey.make(meeting: resumed, library: library, space: engine.space)!
        _ = try await repository.beginSpeakerRecognition(meetingID: resumed.id, key: key)
        let restarted = service()
        await restarted.processPending()
        check(try await load(resumed.id).speakerRecognition?.state == .completed, "Restart resumes unfinished recognition")

        // A late result must not publish after a trim or a profile-library change.
        let stale = try await create()
        let currentLibrary = try await repository.savedPeopleLibrary()
        let staleKey = SpeakerRecognitionKey.make(meeting: stale, library: currentLibrary, space: engine.space)!
        let workID = try await repository.beginSpeakerRecognition(meetingID: stale.id, key: staleKey)
        _ = try await repository.setAudioSelection(meetingID: stale.id, expectedSelectionID: nil, expectedAudioID: stale.audioRevisionID!, range: .init(start: 1, end: 5))
        do {
            try await repository.completeSpeakerRecognition(meetingID: stale.id, workID: workID, key: staleKey, assignments: [])
            preconditionFailure("Trimmed input accepted a late recognition result")
        } catch SpeakerIdentityError.staleInput { }

        // Enrollment is also fenced against a concurrent trim.
        let race = try await create()
        await engine.holdNext()
        let renameTask = Task { try await voices.rename(meetingID: race.id, request: request(race, "Race")) }
        for _ in 0..<1000 { if await engine.isWaiting() { break }; try await Task.sleep(for: .milliseconds(1)) }
        check(await engine.isWaiting(), "Inference reached the concurrency gate")
        _ = try await repository.setAudioSelection(meetingID: race.id, expectedSelectionID: nil, expectedAudioID: race.audioRevisionID!, range: .init(start: 1, end: 5))
        await engine.release()
        check(try await renameTask.value == .failed, "A concurrent trim must fence enrollment while retaining the name")
        check(try await repository.savedPeopleLibrary().voices.allSatisfy { $0.meetingID != race.id }, "Stale enrollment never publishes")

        // Profiles are independent of source recordings and old series stores.
        _ = try await repository.beginDeletion(meetingID: enrollment.id)
        try await repository.completeDeletion(meetingID: enrollment.id)
        check(try await repository.savedPeopleLibrary().voices.contains { $0.meetingID == enrollment.id }, "Deleting a source meeting preserves its explicitly taught voice")
        try await repository.updateSavedPerson(id: alex.id, name: "Alexander")
        check(try await repository.savedPeopleLibrary().people.first { $0.id == alex.id }?.name == "Alexander", "People manager renames a stable person")
        try await repository.forgetSavedVoice(personID: alex.id)
        check(try await repository.savedPeopleLibrary().voices.allSatisfy { $0.personID != alex.id }, "Forget removes all this person's samples")
        check(try await load(probe.id).speakerNames?.first?.name == "Alexander", "Forget keeps explicit names")
        check(try await load(unknown.id).speakerRecognition == nil, "Library changes invalidate automatic assignments")
        let reloaded = LocalMeetingRepository(root: root)
        check(try await reloaded.savedPeopleLibrary() == repository.savedPeopleLibrary(), "People and profiles persist across restart")
        // Identical display names from separate sources must not combine rows or rename targets.
        let sourceA = UUID(), sourceB = UUID(), speakerA = UUID(), speakerB = UUID(), audioID = UUID()
        let span = AudioRange(start: 0, end: 6)
        let segmentA = TimedTranscriptSegment(id: UUID(), text: "One", originalRange: span, language: nil, sourceID: sourceA, unverifiedSpeakerLabel: "Speaker 1")
        let segmentB = TimedTranscriptSegment(id: UUID(), text: "Two", originalRange: span, language: nil, sourceID: sourceB, unverifiedSpeakerLabel: "Speaker 1")
        let collision = Meeting(id: UUID(), title: "Same names", createdAt: .now,
            audio: [AudioSource(id: sourceA, kind: "application", chunks: []), AudioSource(id: sourceB, kind: "microphone", chunks: [])], audioRevisionID: audioID,
            transcriptRevisions: [.init(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, text: "One Two", segments: [segmentA, segmentB])],
            diarizationRevisions: [.init(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil, provenance: .init(modelID: "fixture", modelVersion: "1", runtimeVersion: "fixture"),
                turns: [.init(id: UUID(), sourceID: sourceA, speakerID: speakerA, originalRange: span), .init(id: UUID(), sourceID: sourceB, speakerID: speakerB, originalRange: span)])])
        try await repository.save(collision)
        let rows = TranscriptSpeakerIndex(meeting: collision).speakerRows(in: [segmentA, segmentB])
        check(rows.count == 2 && rows[0].reference != rows[1].reference, "Identical names on distinct sources remain separate")
        _ = try await voices.rename(meetingID: collision.id, request: request(collision, "Only first"))
        let collisionResult = try await load(collision.id)
        let collisionIndex = TranscriptSpeakerIndex(meeting: collisionResult)
        check(collisionIndex.label(for: segmentA) == "Only first" && collisionIndex.label(for: segmentB) == "Speaker 1", "Renaming one source must not rename its namesake")

        _ = try await voices.rename(meetingID: collision.id, request: request(collisionResult, "Audio"))
        let reservedName = try await load(collision.id)
        check(TranscriptSpeakerIndex(meeting: reservedName).speakerRows(in: [segmentA, segmentB]).count == 2, "A real name matching a source label must remain editable")

        // A subsequent transcript-level speaker correction supersedes a saved binding.
        let manualMeeting = try await create()
        _ = try await voices.rename(meetingID: manualMeeting.id, request: request(manualMeeting, "Original"))
        let originalSegment = manualMeeting.transcriptRevisions[0].segments![0]
        _ = try await repository.editTranscript(meetingID: manualMeeting.id, expectedRevisionID: manualMeeting.transcriptRevisions[0].id,
            edit: .segments([.init(segmentID: originalSegment.id, text: originalSegment.text, speakerLabel: "Manual correction", updatesSpeakerLabel: true)]))
        let manualResult = try await load(manualMeeting.id)
        check(TranscriptSpeakerIndex(meeting: manualResult).label(for: manualResult.transcriptRevisions.last!.segments![0]) == "Manual correction", "Later explicit transcript names take precedence")
        check(try await repository.savedPeopleLibrary().voices.allSatisfy { $0.meetingID != manualMeeting.id }, "An explicit correction removes its obsolete teaching sample")

        let libraryRace = try await create()
        let beforeLibraryChange = try await repository.savedPeopleLibrary()
        let libraryKey = SpeakerRecognitionKey.make(meeting: libraryRace, library: beforeLibraryChange, space: engine.space)!
        let libraryWork = try await repository.beginSpeakerRecognition(meetingID: libraryRace.id, key: libraryKey)
        try await repository.updateSavedPerson(id: alex.id, name: "Alex Updated")
        do {
            try await repository.completeSpeakerRecognition(meetingID: libraryRace.id, workID: libraryWork, key: libraryKey, assignments: [])
            preconditionFailure("Changed profiles accepted an old recognition result")
        } catch SpeakerIdentityError.staleInput { }
        let deletedProbe = try await create()
        let deletionLibrary = try await repository.savedPeopleLibrary()
        let deletionKey = SpeakerRecognitionKey.make(meeting: deletedProbe, library: deletionLibrary, space: engine.space)!
        let deletionWork = try await repository.beginSpeakerRecognition(meetingID: deletedProbe.id, key: deletionKey)
        _ = try await repository.beginDeletion(meetingID: deletedProbe.id)
        do {
            try await repository.completeSpeakerRecognition(meetingID: deletedProbe.id, workID: deletionWork, key: deletionKey, assignments: [])
            preconditionFailure("Deleted meeting accepted recognition")
        } catch LocalMeetingRepository.StorageError.deletionPending { }

        // Post-call detection is scheduled automatically once for eligible recordings.
        let rawID = UUID(), rawAudio = UUID(), rawSource = UUID()
        let raw = Meeting(id: rawID, title: "Post-call", createdAt: .now,
            audio: [.init(id: rawSource, kind: "application", chunks: [.init(id: UUID(), relativePath: "\(rawID)/raw.wav", originalRange: span)])],
            audioRevisionID: rawAudio, recordingSession: .init(state: .finished, activeDuration: 6), postCallSpeakerDetection: true)
        try await repository.save(raw)
        var detectionCalls = 0
        let automatic = SavedVoiceService(repository: repository, registry: registry, engine: { engine }, detectSpeakers: { id in
            detectionCalls += 1
            let provenance = DiarizationProvenance(modelID: "fixture", modelVersion: "1", runtimeVersion: "fixture")
            let job = UUID()
            try! await repository.enqueueDiarization(meetingID: id, job: .init(id: job, inputRevisionID: rawAudio, originalRange: nil, provenance: provenance, state: .queued))
            try! await repository.startDiarization(meetingID: id, jobID: job)
            try! await repository.completeDiarization(meetingID: id, jobID: job, revision: .init(id: UUID(), sourceAudioRevisionID: rawAudio, originalRange: nil, provenance: provenance,
                turns: [.init(id: UUID(), sourceID: rawSource, speakerID: UUID(), originalRange: span)]))
        })
        await automatic.processPending()
        await automatic.processPending()
        check(detectionCalls == 1, "Post-call detection must be automatic and idempotent")
        check(try await load(raw.id).speakerRecognition?.state == .completed, "Recognition follows post-call detection")

        // Older Rename stored explicit transcript labels. Re-detection must not
        // turn one named person into duplicate rows or discard their teaching.
        let legacyRepository = LocalMeetingRepository(root: root.appendingPathComponent("legacy"))
        let legacyEngine = SavedVoiceFixtureEngine()
        let legacyService = SavedVoiceService(repository: legacyRepository, registry: SpeakerIdentityWorkRegistry(), engine: { legacyEngine })
        let legacySource = UUID(), legacyAudio = UUID(), firstSpeaker = UUID(), secondSpeaker = UUID()
        let legacySegments = [
            TimedTranscriptSegment(id: UUID(), text: "First", originalRange: .init(start: 0, end: 6), language: nil, sourceID: legacySource),
            TimedTranscriptSegment(id: UUID(), text: "Second", originalRange: .init(start: 6, end: 12), language: nil, sourceID: legacySource)
        ]
        let legacyProvenance = DiarizationProvenance(modelID: "fixture", modelVersion: "1", runtimeVersion: "fixture")
        let legacyDetection = DiarizationRevision(id: UUID(), sourceAudioRevisionID: legacyAudio, originalRange: nil, provenance: legacyProvenance,
            turns: [.init(id: UUID(), sourceID: legacySource, speakerID: firstSpeaker, originalRange: .init(start: 0, end: 6)),
                    .init(id: UUID(), sourceID: legacySource, speakerID: secondSpeaker, originalRange: .init(start: 6, end: 12))])
        let legacy = Meeting(id: UUID(), title: "Legacy names", createdAt: .now,
            audio: [.init(id: legacySource, kind: "application", chunks: [.init(id: UUID(), relativePath: "legacy.wav", originalRange: .init(start: 0, end: 12))])],
            audioRevisionID: legacyAudio, recordingSession: .init(state: .finished, activeDuration: 12),
            transcriptRevisions: [.init(id: UUID(), sourceAudioRevisionID: legacyAudio, originalRange: nil, text: "First Second", segments: legacySegments)],
            diarizationRevisions: [legacyDetection])
        try await legacyRepository.save(legacy)
        var importedTranscript = legacy.transcriptRevisions[0]
        importedTranscript.origin = .imported
        importedTranscript.segments = legacySegments.map { .init(id: $0.id, text: $0.text, originalRange: $0.originalRange,
            language: $0.language, sourceID: $0.sourceID, unverifiedSpeakerLabel: "Imported person") }
        let importedMeeting = Meeting(id: UUID(), title: "Imported labels", createdAt: .now, audio: legacy.audio,
            audioRevisionID: legacyAudio, recordingSession: legacy.recordingSession,
            transcriptRevisions: [importedTranscript], diarizationRevisions: legacy.diarizationRevisions)
        try await legacyRepository.save(importedMeeting)
        await legacyService.processPending()
        check(try await legacyRepository.savedPeopleLibrary().voices.isEmpty, "Imported labels must never teach voices automatically")
        _ = try await legacyRepository.editTranscript(meetingID: legacy.id, expectedRevisionID: legacy.transcriptRevisions[0].id,
            edit: .segments(legacySegments.map { .init(segmentID: $0.id, text: $0.text, speakerLabel: "Taylor", updatesSpeakerLabel: true) }))
        var legacyNamed = try await legacyRepository.list().first { $0.id == legacy.id }!
        let legacyRows = TranscriptSpeakerIndex(meeting: legacyNamed).speakerRows(in: legacyNamed.transcriptRevisions.last!.segments!)
        check(legacyRows.count == 1 && legacyRows[0].segments.count == 2, "Explicit same-source transcript names group across model clusters")
        await legacyService.processPending()
        var legacyLibrary = try await legacyRepository.savedPeopleLibrary()
        check(legacyLibrary.people.count == 1 && legacyLibrary.voices.count == 1, "Recover earlier explicit renames as usable saved voices")
        await legacyService.processPending()
        check(try await legacyRepository.savedPeopleLibrary().voices.count == 1, "Legacy enrollment is idempotent")
        legacyNamed = try await legacyRepository.list().first { $0.id == legacy.id }!
        let legacyReference = legacyRows[0].reference
        check(try await legacyService.rename(meetingID: legacy.id, request: .init(reference: legacyReference,
            audioRevisionID: legacyAudio, transcriptRevisionID: legacyNamed.transcriptRevisions.last?.id, name: "Taylor Updated")) == .saved,
            "A grouped legacy row can be renamed and enrolled")
        let detectionJob = UUID()
        try await legacyRepository.enqueueDiarization(meetingID: legacy.id, job: .init(id: detectionJob, inputRevisionID: legacyAudio,
            originalRange: nil, provenance: legacyProvenance, state: .queued))
        try await legacyRepository.startDiarization(meetingID: legacy.id, jobID: detectionJob)
        try await legacyRepository.completeDiarization(meetingID: legacy.id, jobID: detectionJob,
            revision: .init(id: UUID(), sourceAudioRevisionID: legacyAudio, originalRange: nil, provenance: legacyProvenance,
                turns: legacyDetection.turns.map { .init(id: UUID(), sourceID: $0.sourceID, speakerID: UUID(), originalRange: $0.originalRange) }))
        legacyNamed = try await legacyRepository.list().first { $0.id == legacy.id }!
        let redetectedRows = TranscriptSpeakerIndex(meeting: legacyNamed).speakerRows(in: legacyNamed.transcriptRevisions.last!.segments!)
        check(redetectedRows.count == 1 && redetectedRows[0].label == "Taylor Updated", "Detection preserves renamed speech and grouped rows")
        legacyLibrary = try await legacyRepository.savedPeopleLibrary()
        check(legacyLibrary.voices.count == 1, "Detection must not erase an explicitly taught voice")
        // Only this meeting taught Taylor. Re-detected anonymous clusters must
        // still match, without training from those automatic assignments.
        await legacyService.processPending()
        legacyNamed = try await legacyRepository.list().first { $0.id == legacy.id }!
        check(legacyNamed.speakerRecognition?.assignments.count == 2, "Re-detection recognizes voices taught in the same meeting")
        let recoveredCount = try await legacyRepository.savedPeopleLibrary().voices.count
        await legacyService.processPending()
        check(try await legacyRepository.savedPeopleLibrary().voices.count == recoveredCount, "Same-meeting recognition never self-trains after explicit legacy-name recovery")
        // The recovered profile now identifies an unrelated recording.
        let legacyProbe = Meeting(id: UUID(), title: "Another call", createdAt: .now, audio: legacy.audio,
            audioRevisionID: legacyAudio, recordingSession: legacy.recordingSession,
            transcriptRevisions: legacy.transcriptRevisions, diarizationRevisions: legacy.diarizationRevisions)
        try await legacyRepository.save(legacyProbe)
        await legacyService.processPending()
        let legacyRecognized = try await legacyRepository.list().first { $0.id == legacyProbe.id }!
        check(legacyRecognized.speakerRecognition?.assignments.count == 2, "Recovered voice names clusters in another recording")
        let probeReference = TranscriptSpeakerIndex(meeting: legacyRecognized).reference(for: legacySegments[0])
        _ = try await legacyService.rename(meetingID: legacyProbe.id, request: .init(reference: probeReference,
            audioRevisionID: legacyAudio, transcriptRevisionID: legacyProbe.transcriptRevisions.last?.id, name: "Taylor Updated"))
        let probeJob = UUID()
        try await legacyRepository.enqueueDiarization(meetingID: legacyProbe.id, job: .init(id: probeJob,
            inputRevisionID: legacyAudio, originalRange: nil, provenance: legacyProvenance, state: .queued))
        try await legacyRepository.startDiarization(meetingID: legacyProbe.id, jobID: probeJob)
        try await legacyRepository.completeDiarization(meetingID: legacyProbe.id, jobID: probeJob,
            revision: .init(id: UUID(), sourceAudioRevisionID: legacyAudio, originalRange: nil, provenance: legacyProvenance,
                turns: legacyDetection.turns.map { .init(id: UUID(), sourceID: $0.sourceID, speakerID: UUID(), originalRange: $0.originalRange) }))
        let preservedProbe = try await legacyRepository.list().first { $0.id == legacyProbe.id }!
        check(TranscriptSpeakerIndex(meeting: preservedProbe).label(for: preservedProbe.transcriptRevisions.last!.segments![0]) == "Taylor Updated",
            "A current manual binding survives replacement of diarization IDs")
        check(try await legacyRepository.savedPeopleLibrary().voices.contains { $0.meetingID == legacyProbe.id }, "Re-detection preserves the current binding's training sample")
        check(TranscriptSpeakerIndex(meeting: preservedProbe).label(for: preservedProbe.transcriptRevisions.last!.segments![1]).hasPrefix("Speaker "),
            "Re-detection must not convert a previous automatic match into a manual name")

        try await groupedRecognitionCheck(root: root.appendingPathComponent("grouped"))
        print("Saved voice checks passed: enrollment, recognition, recovery, stale work, legacy names, duplicate rows, and re-detection")
    }

    @MainActor static func groupedRecognitionCheck(root: URL) async throws {
        func check(_ value: Bool, _ message: String = "Grouped speaker regression") { precondition(value, message) }
        let repository = LocalMeetingRepository(root: root)
        let engine = SavedVoiceFixtureEngine()
        let service = SavedVoiceService(repository: repository, registry: SpeakerIdentityWorkRegistry(), engine: { engine })
        let oleg = SavedPerson(id: UUID(), name: "Oleg"), alex = SavedPerson(id: UUID(), name: "Alex")
        let audioID = UUID(), sourceA = UUID(), sourceB = UUID(), meetingID = UUID()
        var segments: [TimedTranscriptSegment] = []
        for n in 0..<5 {
            let start = Double(n) * 6
            let range = AudioRange(start: start, end: start + 5)
            let source = n % 2 == 0 ? sourceA : sourceB
            segments.append(TimedTranscriptSegment(id: UUID(), text: "Distinct speech \(n)",
                originalRange: range, language: nil, sourceID: source))
        }
        let diarization = DiarizationRevision(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil,
            provenance: .init(modelID: "fixture", modelVersion: "1", runtimeVersion: "fixture"),
            turns: segments.map { .init(id: UUID(), sourceID: $0.sourceID!, speakerID: UUID(), originalRange: $0.originalRange!) })
        let meeting = Meeting(id: meetingID, title: "Grouped speakers", createdAt: .now,
            audio: [sourceA, sourceB].enumerated().map { offset, source in
                .init(id: source, kind: offset == 0 ? "microphone" : "application",
                    chunks: [.init(id: UUID(), relativePath: "\(meetingID)/\(source).wav", originalRange: .init(start: 0, end: 30))])
            }, audioRevisionID: audioID,
            transcriptRevisions: [.init(id: UUID(), sourceAudioRevisionID: audioID, originalRange: nil,
                text: segments.map(\.text).joined(separator: " "), segments: segments)], diarizationRevisions: [diarization])
        struct Snapshot: Encodable {
            let version = 2
            let meetings: [Meeting]
            let series: [MeetingSeries] = []
            let savedPeople: SavedPeopleLibrary
        }
        let library = SavedPeopleLibrary(version: UUID(), people: [oleg, alex], voices: [])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(Snapshot(meetings: [meeting], savedPeople: library)).write(to: root.appendingPathComponent("meetings.json"))
        func load() async throws -> Meeting { try await repository.list()[0] }
        func rows(_ value: Meeting) -> [TranscriptSpeakerIndex.SpeakerRow] {
            TranscriptSpeakerIndex(meeting: value).speakerRows(in: value.transcriptRevisions.last!.segments!)
        }
        func names(_ value: Meeting) -> [String] { rows(value).map(\.label) }
        let resolver = TranscriptSpeakerIndex(meeting: meeting)
        let references = segments.map { resolver.reference(for: $0) }
        let matches = (0..<4).map { n in
            let person = n < 2 ? oleg : alex
            return RecognizedPerson(reference: references[n], personID: person.id, name: person.name)
        }
        let key = SpeakerRecognitionKey.make(meeting: meeting, library: library, space: engine.space)!
        let work = try await repository.beginSpeakerRecognition(meetingID: meetingID, key: key)
        try await repository.completeSpeakerRecognition(meetingID: meetingID, workID: work, key: key, assignments: matches)
        let recognized = try await load()
        check(names(recognized) == ["Oleg", "Alex", "Speaker 5"])
        check(rows(recognized)[0].references.count == 2 && rows(recognized)[1].references.count == 2)
        let hidden = resolver.speakerRows(in: segments, hiddenIDs: [segments[0].id])
        check(hidden.count == 4)
        let groupedHidden = TranscriptSpeakerIndex(meeting: recognized).speakerRows(in: segments, hiddenIDs: [segments[0].id])
        check(groupedHidden[0].references.count == 2 && groupedHidden[0].segments.count == 1)

        // Legacy completed work is promoted on read before its first invalidation.
        var legacy = recognized
        legacy.speakerRecognitionSnapshot = nil
        var legacyKey = key
        legacyKey.matchingVersion = nil
        legacy.speakerRecognition = .init(id: work, key: legacyKey, state: .completed, assignments: matches)
        let legacyRoot = root.appendingPathComponent("legacy")
        try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
        try JSONEncoder().encode(Snapshot(meetings: [legacy], savedPeople: library)).write(to: legacyRoot.appendingPathComponent("meetings.json"))
        let legacyRepository = LocalMeetingRepository(root: legacyRoot)
        _ = try await legacyRepository.nameSpeaker(meetingID: meetingID, request: .init(reference: references[4],
            audioRevisionID: audioID, transcriptRevisionID: meeting.transcriptRevisions.last!.id, name: "Женя"))
        check(names(try await legacyRepository.list()[0]) == ["Oleg", "Alex", "Женя"])

        await engine.configure(path: meeting.audio[0].chunks[0].relativePath, vector: [0, 0])
        await engine.holdNext()
        let rename = Task { try await service.rename(meetingID: meetingID, request: .init(reference: references[4],
            audioRevisionID: audioID, transcriptRevisionID: meeting.transcriptRevisions.last!.id, name: "Женя")) }
        for _ in 0..<1000 { if await engine.isWaiting() { break }; try await Task.sleep(for: .milliseconds(1)) }
        check(await engine.isWaiting())
        check(names(try await load()) == ["Oleg", "Alex", "Женя"], "Names remain visible during enrollment")
        await engine.release()
        check(try await rename.value == .failed)
        check(names(try await load()) == ["Oleg", "Alex", "Женя"], "Enrollment failure retains names")
        let reloaded = LocalMeetingRepository(root: root)
        check(names(try await reloaded.list()[0]) == ["Oleg", "Alex", "Женя"])

        let current = try await load(), currentLibrary = try await repository.savedPeopleLibrary()
        let retryKey = SpeakerRecognitionKey.make(meeting: current, library: currentLibrary, space: engine.space)!
        let retry = try await repository.beginSpeakerRecognition(meetingID: meetingID, key: retryKey)
        check(names(try await load()) == ["Oleg", "Alex", "Женя"], "Running recognition preserves display")
        try await repository.completeSpeakerRecognition(meetingID: meetingID, workID: retry, key: retryKey, assignments: [], failed: true)
        check(names(try await load()) == ["Oleg", "Alex", "Женя"], "Failed recognition preserves display")

        // Stale grouped input cannot leave a partial name or add a saved person.
        let before = try await load(), beforeLibrary = try await repository.savedPeopleLibrary()
        do {
            _ = try await repository.nameSpeakers(meetingID: meetingID, request: .init(reference: references[0],
                audioRevisionID: audioID, transcriptRevisionID: meeting.transcriptRevisions.last!.id,
                name: "Rejected", additionalReferences: [.init(sourceID: UUID(), speakerID: UUID())]))
            preconditionFailure("Invalid grouped member accepted")
        } catch SpeakerIdentityError.staleInput { }
        check(try await load() == before)
        check(try await repository.savedPeopleLibrary() == beforeLibrary)
        let olegRow = rows(before)[0]
        _ = try await repository.nameSpeakers(meetingID: meetingID, request: .init(reference: olegRow.reference,
            audioRevisionID: audioID, transcriptRevisionID: meeting.transcriptRevisions.last!.id,
            name: "Oleg corrected", additionalReferences: Array(olegRow.references.dropFirst())))
        let corrected = try await load()
        check(names(corrected) == ["Oleg corrected", "Alex", "Женя"])
        check(corrected.speakerNames!.filter { $0.name == "Oleg corrected" }.count == 2)
        check(rows(before)[0].id == rows(recognized)[0].id, "Person row identity survives unrelated rename")
        do {
            try await repository.completeSpeakerRecognition(meetingID: meetingID, workID: retry, key: retryKey, assignments: matches)
            preconditionFailure("Late recognition overwrote a rename")
        } catch SpeakerIdentityError.staleInput { }
        try await repository.updateSavedPerson(id: alex.id, name: "Alex Updated")
        check(names(try await load()) == ["Oleg corrected", "Alex Updated", "Женя"])
        try await repository.forgetSavedVoice(personID: alex.id)
        let forgotten = try await load()
        check(!names(forgotten).contains("Alex Updated") && names(forgotten).contains("Oleg corrected"))

        // Identical spelling never joins distinct saved identities.
        var namesakes = recognized
        namesakes.speakerRecognitionSnapshot!.assignments[2].name = "Oleg"
        namesakes.speakerRecognitionSnapshot!.assignments[3].name = "Oleg"
        check(rows(namesakes).count == 3 && rows(namesakes)[0].id != rows(namesakes)[1].id)
        _ = try await repository.setAudioSelection(meetingID: meetingID, expectedSelectionID: nil,
            expectedAudioID: audioID, range: .init(start: 1, end: 29))
        check(try await load().speakerRecognitionSnapshot == nil, "Media edits invalidate display matches")
    }

}
