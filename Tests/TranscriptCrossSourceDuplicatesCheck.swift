import Foundation

@main struct TranscriptCrossSourceDuplicatesCheck {
    static func main() {
        let mic = UUID(), audio = UUID()
        func row(_ text: String, _ source: UUID, _ start: Double, _ end: Double, uncertain: Bool? = nil) -> TimedTranscriptSegment {
            .init(id: UUID(), text: text, originalRange: .init(start: start, end: end), language: nil,
                  sourceID: source, isTimingUncertain: uncertain)
        }
        let long = row("Ну блин ну и эти тоже товарищи хороши ну что это", audio, 1, 5)
        let first = row("Ну блин ну эти тоже товарищи хороши", mic, 1, 3)
        let second = row("Ну что это", mic, 3, 5)
        let repeatedLater = row("Ну что это", mic, 20, 22)
        let sameSource = row("Ну что это", audio, 3, 5)
        let uncertain = row("Ну что это", mic, 3, 5, uncertain: true)
        let result = TranscriptCrossSourceDuplicates.hiddenIDs([long, first, second, repeatedLater, sameSource, uncertain])
        precondition(result == Set([first.id, second.id, uncertain.id]))
        let fragment = row("хаос.", audio, 806.88, 807.16, uncertain: true)
        let echoFragment = row("хаос.", mic, 806.89, 807.17, uncertain: true)
        let speech = row("Хаос, потому что например мемори чата приведет неизвестно к чему потому что если сменить асет во время работы то что потом получится черт то знает неуверен", audio, 806.92, 818.76)
        let echoSpeech = row("Хаос, потому что например мемори чата приведет неизвестно к чему потому что если сменить асет во время работы то что потом получится черт то знает не уверен", mic, 806.93, 818.77)
        let removed = TranscriptCrossSourceDuplicates.hiddenIDs([fragment, echoFragment, speech, echoSpeech])
        precondition(removed.contains(fragment.id) && removed.contains(echoFragment.id))
        precondition(removed.intersection([speech.id, echoSpeech.id]).count == 1)
        let different = row("Хаос, потому что например совсем другие слова и совсем другая речь не должна пропадать во время работы если кто то что то говорит", mic, 806.93, 818.77)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([speech, different]).isEmpty)
        let enclosing = row("a distinctive phrase with several useful words", audio, 0, 100)
        let nested = row("distinctive phrase with several useful words", mic, 90, 91)
        let boundary = row("distinctive phrase with several useful words", mic, 101, 102)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([nested, boundary, enclosing]) == [nested.id])
        let equalA = row("three identical spoken words", audio, 1, 2)
        let equalB = row("three identical spoken words", mic, 1, 2)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([equalA, equalB]) == [equalB.id])
        // Independent recognizers disagree on Russian word boundaries and endings.
        let remote = row("10 паскалено другого стро, и было бы, чтобы неплохо понимало, о чем ты спрашиваешь сейчас в этот момент.", audio, 229, 239)
        let leaked = row("10 паскале на другом сто, и было бы, чтобы неплохо понимало, о чем ты спрашиваешь сейчас в твомент.", mic, 229.06, 239.06)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([leaked, remote], preferredSourceIDs: [audio]) == [leaked.id])
        let recoveredCopy = row("мы храним тоже на ажур оттуда их собираем", mic, 69, 80, uncertain: true)
        let original = row("имиджи мы храним тоже на ажур оттуда их собираем и используем google cloud", audio, 69, 80)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([recoveredCopy, original], preferredSourceIDs: [audio]) == [recoveredCopy.id])
        // Prefer application audio even if its copy is shorter or appears later.
        let shorterRemote = row("these distinctive spoken words describe the current meeting configuration", audio, 1, 5)
        let longerMic = row("these distinctive spoken words describe the current meeting configuration today", mic, 1.06, 5.06)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([longerMic, shorterRemote], preferredSourceIDs: [audio]) == [longerMic.id])
        // Shared timing and a short generic response do not establish echo.
        let meaningA = row("Ну да, хорошее значение.", mic, 245, 247, uncertain: true)
        let meaningB = row("Ну да, хорошее звучение.", audio, 245, 247)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([meaningA, meaningB], preferredSourceIDs: [audio]).isEmpty)
        let otherTime = row(original.text, mic, 90, 100, uncertain: true)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([original, otherTime], preferredSourceIDs: [audio]).isEmpty)
        let differentSpeaker = row("these distinctive spoken words describe an entirely different subject and request", mic, 1, 5)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([shorterRemote, differentSpeaker], preferredSourceIDs: [audio]).isEmpty)
        let negated = row("these distinctive spoken words do not describe the current meeting configuration", mic, 1, 5)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([shorterRemote, negated], preferredSourceIDs: [audio]).isEmpty)
        let numberA = row("these distinctive spoken words describe the current meeting configuration 10", audio, 1, 5)
        let numberB = row("these distinctive spoken words describe the current meeting configuration 20", mic, 1, 5)
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs([numberA, numberB], preferredSourceIDs: [audio]).isEmpty)
        // One hour of one-second rows from two sources, with a duplicate per second.
        var hour: [TimedTranscriptSegment] = []
        var expected = Set<UUID>()
        for second in 0..<3600 {
            let first = row("distinctive spoken phrase number \(second)", audio, Double(second), Double(second) + 0.5)
            let secondRow = row("distinctive spoken phrase number \(second)", mic, Double(second), Double(second) + 0.5)
            hour.append(contentsOf: [first, secondRow]); expected.insert(secondRow.id)
        }
        let started = Date()
        precondition(TranscriptCrossSourceDuplicates.hiddenIDs(hour) == expected)
        print("One-hour transcript duplicate preparation: \(Date().timeIntervalSince(started)) seconds")
        let fragments = [row("Start of", audio, 0, 1), row("the sentence.", audio, 1, 2),
                         row("Next sentence", audio, 2, 3), row("another speaker", audio, 3, 4),
                         row("after a pause", audio, 10, 11), row("other source", mic, 11, 12),
                         row("uncertain", mic, 12, 13, uncertain: true)]
        let names = ["Speaker 1", "Speaker 1", "Speaker 1", "Speaker 2", "Speaker 2", "Speaker 2", "Speaker 2"]
        let items = fragments.enumerated().map { TranscriptPassages.Item(index: $0.offset, segment: $0.element, speaker: names[$0.offset]) }
        let passages = TranscriptPassages.group(items)
        precondition(passages.map(\.text) == ["Start of the sentence.", "Next sentence", "another speaker", "after a pause", "other source", "uncertain"])
        precondition(passages.first?.items.map(\.index) == [0, 1])
        let unknown = [TranscriptPassages.Item(index: 0, segment: fragments[0], speaker: "Audio"),
                       TranscriptPassages.Item(index: 1, segment: fragments[1], speaker: "Audio")]
        precondition(TranscriptPassages.group(unknown).map(\.text) == ["Start of the sentence."])
        let singleWords = [row("Yes.", audio, 0, 0.4), row("That", audio, 0.4, 0.8), row("works.", audio, 0.8, 1.2)]
        let wordItems = singleWords.enumerated().map { TranscriptPassages.Item(index: $0.offset, segment: $0.element, speaker: "Unknown speaker") }
        precondition(TranscriptPassages.group(wordItems).map(\.text) == ["Yes. That works."])
        let separate = [TranscriptPassages.Item(index: 0, segment: fragments[0], speaker: "Audio"),
                        TranscriptPassages.Item(index: 1, segment: fragments[1], speaker: "Speaker 1"),
                        TranscriptPassages.Item(index: 2, segment: fragments[5], speaker: "Speaker 1"),
                        TranscriptPassages.Item(index: 3, segment: fragments[6], speaker: "Speaker 1")]
        precondition(TranscriptPassages.group(separate).count == 4)
        print("Cross-source duplicate check passed")
    }
}
