#if DEBUG
    import Foundation
    import AVFoundation

    /// An isolated, disposable library for visual checks. Enabled only by a debug launch argument.
    enum DesignPreviewFixture {
        private static let notePreviewDirectory = "OpenMeetingNotes-AINotesPreview"

        private struct Snapshot: Encodable {
            let version = 2
            let meetings: [Meeting]
            let series: [MeetingSeries] = []
            var savedPeople: SavedPeopleLibrary? = nil
        }

        static func usesNoteFixture(root: URL) -> Bool {
            root.lastPathComponent == notePreviewDirectory
                && CommandLine.arguments.contains("--design-preview")
                && CommandLine.arguments.contains("--design-ai-notes")
        }

        static func prepareNoteProviders(in store: any ProviderConfigurationStore) async throws {
            guard try await store.list().isEmpty else { return }
            let provider = ProviderConfiguration(
                id: UUID(), name: "OpenAI Preview", kind: .openAICompatible,
                baseURL: ProviderKind.openAICompatible.defaultBaseURL,
                model: ProviderKind.openAICompatible.defaultModel, credentialID: UUID()
            )
            try await store.save(provider, newSecret: nil)
            try await store.select(id: provider.id)
        }

        struct FailedNoteGeneration: NoteGenerating {
            func generate(_ request: NoteGenerationRequest) async throws -> NoteDraft {
                try await Task.sleep(for: .seconds(10))
                throw NoteGenerationError.remoteFailure
            }
        }

        static func liveWarningStatus(for meeting: Meeting)
            -> LiveSessionStatus?
        {
            guard CommandLine.arguments.contains("--design-live-warning") else {
                return nil
            }
            return .init(
                tracks: Dictionary(
                    uniqueKeysWithValues: meeting.audio.map {
                        (
                            $0.id,
                            LiveTranscriptionSnapshot(
                                state: .unavailable,
                                hypothesis: nil,
                                latestFinal: nil,
                                gapCount: 0,
                                persistenceFailed: false
                            )
                        )
                    }
                ),
                earlierGapCount: 0,
                storageUnavailable: false,
                selectedModelID: nil,
                partialSwitch: false
            )
        }

        static func prepare() -> URL {
            if CommandLine.arguments.contains("--design-language-preferences"),
                let data = try? JSONEncoder().encode(["ru-RU", "en-US"])
            {
                // Process-only defaults; visual checks never change the user's saved preferences.
                var arguments = UserDefaults.standard.volatileDomain(
                    forName: UserDefaults.argumentDomain
                )
                arguments["preferredMeetingLanguages.v1"] = data
                UserDefaults.standard.setVolatileDomain(
                    arguments,
                    forName: UserDefaults.argumentDomain
                )
            }
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    CommandLine.arguments.contains("--design-ai-notes")
                        ? notePreviewDirectory : "OpenMeetingNotes-DesignPreview",
                    isDirectory: true
                )
            let sourceID = UUID()
            let otherSourceID = UUID()
            let revisionID = UUID()
            let recognizedFixture = CommandLine.arguments.contains(
                "--design-recognized-speakers"
            )
            let fixturePeople = SavedPeopleLibrary(
                version: UUID(),
                people: [
                    .init(id: UUID(), name: "Oleg"),
                    .init(id: UUID(), name: "Alex"),
                ],
                voices: []
            )
            let snippets = [
                (
                    "Alex",
                    "Thanks everyone for joining. Let’s lock the scope for this sprint and ship the first iteration."
                ),
                (
                    "Maya",
                    "Agreed — we can test with a small group next week. That should give us the feedback we need."
                ),
                (
                    "Jordan",
                    "I’ll update the plan and share it in the channel today, including the revised timeline and owners."
                ),
                (
                    "Alex",
                    "Great. For scope, let’s confirm we’re focusing on the core onboarding flow, the updated copy, and basic analytics."
                ),
                (
                    "Maya",
                    "That works for me. We should also call out any risks, especially around the analytics integration."
                ),
                (
                    "Jordan",
                    "I’ll add a risk item for the analytics dependency and a follow-up to sync with the data team on Thursday."
                ),
                (
                    "Alex",
                    "Perfect. Let’s aim to have the updated plan and tasks by end of day, and we’ll do a quick check-in early next week."
                ),
            ]
            var segments = snippets.enumerated().map { index, item in
                TimedTranscriptSegment(
                    id: UUID(),
                    text: item.1,
                    originalRange: AudioRange(
                        start: Double(index * 6),
                        end: Double(index * 6 + 5)
                    ),
                    language: "en",
                    sourceID: sourceID,
                    unverifiedSpeakerLabel: item.0
                )
            }
            if CommandLine.arguments.contains("--design-untimed") {
                segments.insert(
                    TimedTranscriptSegment(
                        id: UUID(),
                        text: snippets[2].1,
                        originalRange: nil,
                        language: "en",
                        sourceID: otherSourceID
                    ),
                    at: 3
                )
            }
            let titles = [
                "Product Onboarding Sprint", "Analytics Integration Review",
                "Team Standup", "Roadmap Planning", "Customer Feedback Session",
            ]
            let now = Date()
            let meetings = titles.enumerated().map { index, title in
                var meeting = Meeting(
                    id: UUID(),
                    title: title,
                    createdAt: now.addingTimeInterval(Double(-index * 86400))
                )
                meeting.recordingSession = RecordingSessionMetadata(
                    state: .finished,
                    activeDuration: Double([42, 2527, 906, 2972, 2238][index])
                )
                let voiceFixture = CommandLine.arguments.contains(
                    "--design-saved-voices"
                )
                if index == 0 || (voiceFixture && index == 1) {
                    let chunkID = UUID()
                    let relativePath =
                        "\(meeting.id.uuidString)/\(sourceID.uuidString)/\(chunkID.uuidString).caf"
                    let audioURL = root.appendingPathComponent("audio")
                        .appendingPathComponent(relativePath)
                    do {
                        try FileManager.default.createDirectory(
                            at: audioURL.deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        let format = AVAudioFormat(
                            standardFormatWithSampleRate: 16_000,
                            channels: 1
                        )!
                        let buffer = AVAudioPCMBuffer(
                            pcmFormat: format,
                            frameCapacity: 16_000 * 42
                        )!
                        buffer.frameLength = buffer.frameCapacity
                        if let samples = buffer.floatChannelData?[0] {
                            for frame in 0..<Int(buffer.frameLength) {
                                samples[frame] = Float(
                                    sin(Double(frame) * 2 * .pi * 220 / 16_000)
                                        * 0.05
                                )
                            }
                        }
                        try AVAudioFile(
                            forWriting: audioURL,
                            settings: format.settings
                        ).write(from: buffer)
                        meeting.audio = [
                            AudioSource(
                                id: sourceID,
                                kind: "microphone",
                                chunks: [
                                    AudioChunk(
                                        id: chunkID,
                                        relativePath: relativePath,
                                        originalRange: AudioRange(
                                            start: 0,
                                            end: 42
                                        )
                                    )
                                ]
                            )
                        ]
                    } catch {
                        NSLog(
                            "Could not prepare design preview audio: %@",
                            error.localizedDescription
                        )
                    }
                    if CommandLine.arguments.contains("--design-untimed")
                        || CommandLine.arguments.contains(
                            "--design-live-warning"
                        )
                    {
                        meeting.audio.append(
                            AudioSource(
                                id: otherSourceID,
                                kind: "application",
                                chunks: []
                            )
                        )
                    }
                    meeting.audioRevisionID = revisionID
                    let original = TranscriptRevision(
                        id: UUID(),
                        sourceAudioRevisionID: revisionID,
                        originalRange: nil,
                        text: snippets.map(\.1).joined(separator: " "),
                        segments: segments
                    )
                    meeting.transcriptRevisions = [original]
                    if CommandLine.arguments.contains(
                        "--design-speaker-duplicates"
                    ) {
                        var anonymous = original
                        anonymous.segments = segments.map { segment in
                            .init(
                                id: segment.id,
                                text: segment.text,
                                originalRange: segment.originalRange,
                                language: segment.language,
                                sourceID: sourceID
                            )
                        }
                        meeting.transcriptRevisions = [
                            anonymous,
                            .init(
                                id: UUID(),
                                sourceAudioRevisionID: revisionID,
                                originalRange: nil,
                                text: original.text,
                                segments: segments,
                                origin: .manual,
                                parentRevisionID: anonymous.id
                            ),
                        ]
                        meeting.diarizationRevisions = [
                            .init(
                                id: UUID(),
                                sourceAudioRevisionID: revisionID,
                                originalRange: nil,
                                provenance: .init(
                                    modelID: "preview",
                                    modelVersion: "1",
                                    runtimeVersion: "preview"
                                ),
                                turns: segments.map {
                                    .init(
                                        id: UUID(),
                                        sourceID: sourceID,
                                        speakerID: UUID(),
                                        originalRange: $0.originalRange!
                                    )
                                }
                            )
                        ]
                    }
                    if CommandLine.arguments.contains("--design-live-warning") {
                        meeting.transcriptRevisions = []
                    }
                    if voiceFixture {
                        let ids = Dictionary(
                            uniqueKeysWithValues: ["Alex", "Maya", "Jordan"].map
                            { ($0, UUID()) }
                        )
                        meeting.diarizationRevisions = [
                            .init(
                                id: UUID(),
                                sourceAudioRevisionID: revisionID,
                                originalRange: nil,
                                provenance: .init(
                                    modelID: "preview",
                                    modelVersion: "1",
                                    runtimeVersion: "preview"
                                ),
                                turns: segments.enumerated().map {
                                    offset,
                                    segment in
                                    .init(
                                        id: UUID(),
                                        sourceID: sourceID,
                                        speakerID: ids[snippets[offset].0],
                                        originalRange: segment.originalRange!
                                    )
                                }
                            )
                        ]
                        if index == 1 {
                            meeting.transcriptRevisions[0].segments =
                                segments.enumerated().map { offset, segment in
                                    .init(
                                        id: segment.id,
                                        text: segment.text,
                                        originalRange: segment.originalRange,
                                        language: segment.language,
                                        sourceID: sourceID,
                                        unverifiedSpeakerLabel:
                                            "Speaker \(offset % 3 + 1)"
                                    )
                                }
                        }
                    }
                    if recognizedFixture && index == 0 {
                        let recognizedSegments = segments.enumerated().map {
                            offset,
                            segment in
                            TimedTranscriptSegment(
                                id: segment.id,
                                text: segment.text,
                                originalRange: segment.originalRange,
                                language: segment.language,
                                sourceID: offset % 2 == 0
                                    ? sourceID : otherSourceID
                            )
                        }
                        if let first = meeting.audio.first?.chunks.first {
                            let path =
                                "\(meeting.id)/\(otherSourceID)/preview.caf"
                            let target = root.appendingPathComponent("audio")
                                .appendingPathComponent(path)
                            try? FileManager.default.createDirectory(
                                at: target.deletingLastPathComponent(),
                                withIntermediateDirectories: true
                            )
                            try? FileManager.default.copyItem(
                                at: root.appendingPathComponent("audio")
                                    .appendingPathComponent(first.relativePath),
                                to: target
                            )
                            meeting.audio.append(
                                .init(
                                    id: otherSourceID,
                                    kind: "application",
                                    chunks: [
                                        .init(
                                            id: UUID(),
                                            relativePath: path,
                                            originalRange: first.originalRange
                                        )
                                    ]
                                )
                            )
                        }
                        meeting.transcriptRevisions = [
                            .init(
                                id: original.id,
                                sourceAudioRevisionID: revisionID,
                                originalRange: nil,
                                text: original.text,
                                segments: recognizedSegments
                            )
                        ]
                        meeting.diarizationRevisions = [
                            .init(
                                id: UUID(),
                                sourceAudioRevisionID: revisionID,
                                originalRange: nil,
                                provenance: .init(
                                    modelID: "preview",
                                    modelVersion: "1",
                                    runtimeVersion: "preview"
                                ),
                                turns: recognizedSegments.map {
                                    .init(
                                        id: UUID(),
                                        sourceID: $0.sourceID!,
                                        speakerID: UUID(),
                                        originalRange: $0.originalRange!
                                    )
                                }
                            )
                        ]
                        let resolver = TranscriptSpeakerIndex(meeting: meeting)
                        let matches = recognizedSegments.prefix(6).enumerated()
                            .map { offset, segment in
                                let person = fixturePeople.people[
                                    offset < 3 ? 0 : 1
                                ]
                                return RecognizedPerson(
                                    reference: resolver.reference(for: segment),
                                    personID: person.id,
                                    name: person.name
                                )
                            }
                        let key = SpeakerRecognitionKey.make(
                            meeting: meeting,
                            library: fixturePeople,
                            space: DesignVoiceEmbedding().space
                        )!
                        meeting.speakerRecognition = .init(
                            id: UUID(),
                            key: key,
                            state: .completed,
                            assignments: matches
                        )
                        meeting.speakerRecognitionSnapshot =
                            meeting.speakerRecognition
                    }
                    if CommandLine.arguments.contains(
                        "--design-speaker-failure"
                    ) {
                        meeting.diarizationJobs = [
                            DiarizationJob(
                                id: UUID(),
                                inputRevisionID: revisionID,
                                originalRange: nil,
                                provenance: DiarizationProvenance(
                                    modelID: "community-1",
                                    modelVersion: "preview",
                                    runtimeVersion: "preview"
                                ),
                                state: .failed,
                                failure: .unavailable
                            )
                        ]
                    }
                    if CommandLine.arguments.contains(
                        "--design-transcription-failure"
                    ) {
                        meeting.jobs = [
                            ProcessingJob(
                                id: UUID(),
                                state: .failed,
                                inputRevisionID: revisionID,
                                failure: .unavailable
                            )
                        ]
                    }
                    if CommandLine.arguments.contains("--design-prior-timing") {
                        var edited = segments
                        let row = edited[2]
                        edited[2] = TimedTranscriptSegment(
                            id: row.id,
                            text: row.text,
                            originalRange: nil,
                            language: row.language,
                            sourceID: row.sourceID,
                            unverifiedSpeakerLabel: row.unverifiedSpeakerLabel
                        )
                        meeting.transcriptRevisions.append(
                            TranscriptRevision(
                                id: UUID(),
                                sourceAudioRevisionID: revisionID,
                                originalRange: nil,
                                text: original.text,
                                segments: edited,
                                origin: .manual,
                                parentRevisionID: original.id
                            )
                        )
                    }
                }
                if index == 0, CommandLine.arguments.contains("--design-ai-notes"),
                    let transcript = meeting.transcriptRevisions.last
                {
                    let evidence = segments.filter { $0.originalRange != nil }.map {
                        NoteEvidenceReference(segmentID: $0.id, quote: $0.text)
                    }
                    let draft = NoteDraft(
                        summary: [
                            .init(text: "The team confirmed the sprint scope. The first release covers the core onboarding flow, updated copy, and basic analytics.", evidence: [evidence[3]]),
                            .init(text: "A small group will test the first iteration next week so the team can collect feedback before expanding the rollout.", evidence: [evidence[1]]),
                            .init(text: "The analytics dependency needs a follow-up with the data team.", evidence: [evidence[5]]),
                        ],
                        decisions: [],
                        actions: [
                            .init(text: "Update the sprint plan and share the revised timeline and owners.", owner: nil, dueDate: "today", evidence: [evidence[2]]),
                        ]
                    )
                    var notes = GeneratedNoteRevision(
                        id: UUID(), jobID: UUID(), transcriptRevisionID: transcript.id,
                        providerName: "Preview",
                        model: "preview", destination: URL(fileURLWithPath: "/"), createdAt: now,
                        draft: draft
                    )
                    notes.speakerStateID = NoteValidation.speakerStateID(meeting: meeting)
                    notes.template = NotePromptTemplate.builtIns.first { $0.name == "Daily standup" }
                    meeting.generatedNoteRevisions = [notes]
                }
                return meeting
            }
            do {
                try FileManager.default.createDirectory(
                    at: root,
                    withIntermediateDirectories: true
                )
                try JSONEncoder().encode(
                    Snapshot(
                        meetings: meetings,
                        savedPeople: recognizedFixture ? fixturePeople : nil
                    )
                ).write(
                    to: root.appendingPathComponent("meetings.json"),
                    options: .atomic
                )
            } catch {
                NSLog(
                    "Could not prepare design preview: %@",
                    error.localizedDescription
                )
            }
            return root
        }
    }
    /// Deterministic embeddings only for the isolated signed UI fixture, never real recordings.
    actor DesignVoiceEmbedding: SpeakerFileEmbedding {
        nonisolated let space = SpeakerEmbeddingSpace(
            modelID: "design-fixture",
            modelVersion: "1",
            runtimeVersion: "fixture",
            dimension: 3
        )
        func embed(sample: SpeakerVoiceSample) async throws -> [Float] {
            var vector: [Float] = [0, 0, 0]
            vector[Int(sample.sampleRange.start / 6) % 3] = 1
            return vector
        }
    }
#endif
