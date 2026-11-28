import Foundation

@main struct LocalModelTranscriptMergerCheck {
    static func main() {
        if CommandLine.arguments.count == 3 {
            print(LocalModelTranscriptMerger.trimRepeatedPrefix(CommandLine.arguments[2], after: CommandLine.arguments[1]))
            return
        }
        precondition(LocalModelTranscriptMerger.trimRepeatedPrefix("WORLD, again! More words.", after: "Hello world again") == "More words.")
        precondition(LocalModelTranscriptMerger.trimRepeatedPrefix("Привет мир, продолжение", after: "Да, привет мир") == "продолжение")
        precondition(LocalModelTranscriptMerger.trimRepeatedPrefix("Это короткая проверка распознавания", after: "Была короткая проверка") == "распознавания")
        precondition(LocalModelTranscriptMerger.trimRepeatedPrefix("yes, continue", after: "say yes") == "yes, continue")
        precondition(LocalModelTranscriptMerger.trimRepeatedPrefix("different words", after: "no match") == "different words")
        precondition(LocalModelTranscriptMerger.trimRepeatedPrefix("hello world", after: "hello world").isEmpty)
        let timedWords = [LocalModelTranscriptMerger.TimedWord(text: "hello", start: 0, end: 0.5),
                          .init(text: "world", start: 0.5, end: 1), .init(text: "again", start: 2, end: 2.5)]
        let limit = LocalModelTranscriptMerger.overlapPrefixWordLimit(timedWords, raw: "hello world again", overlap: 2)
        precondition(limit == 2)
        precondition(LocalModelTranscriptMerger.trimRepeatedPrefix("hello world again", after: "hello world again", maxConsumedWords: limit) == "hello world again")
        precondition(LocalModelTranscriptMerger.trimRepeatedPrefix("hello world again", after: "hello world", maxConsumedWords: limit) == "again")
        precondition(LocalModelTranscriptMerger.overlapPrefixWordLimit(timedWords, raw: "different words again", overlap: 2) == 0)
        let sentenceWords = [LocalModelTranscriptMerger.TimedWord(text: "Hello", start: 0, end: 0.5),
                             .init(text: "world.", start: 0.6, end: 1), .init(text: "Next", start: 2, end: 2.5),
                             .init(text: "sentence!", start: 2.6, end: 3)]
        let sentences = LocalModelTranscriptMerger.sentencePieces(sentenceWords, raw: "Hello world. Next sentence!", duration: 4)
        precondition(sentences?.count == 2 && sentences?.last?.start == 2 && sentences?.last?.text == "Next sentence!")
        precondition(LocalModelTranscriptMerger.sentencePieces(sentenceWords, raw: "Hello different world. Next sentence!", duration: 4) == nil)
        let overlappingWords = [LocalModelTranscriptMerger.TimedWord(text: "Hello", start: 0, end: 1),
                                .init(text: "again", start: 0.92, end: 1.2), .init(text: "friend.", start: 2, end: 2.5),
                                .init(text: "", start: 2.4, end: 2.5)]
        precondition(LocalModelTranscriptMerger.sentencePieces(overlappingWords, raw: "Hello again friend.", duration: 3)?.count == 2)
        let pieces = [LocalModelTranscriptMerger.TimedPiece(text: "Hello,", start: 0.2, end: 1.1),
                      .init(text: " world!", start: 1.2, end: 2.0)]
        precondition(LocalModelTranscriptMerger.validatedPieces(pieces, text: "Hello, world!", duration: 3)?.count == 2)
        precondition(LocalModelTranscriptMerger.validatedPieces(pieces, text: "Hello, other world!", duration: 3) == nil)
        precondition(LocalModelTranscriptMerger.validatedPieces(pieces, text: "Hello, world!", duration: 1) == nil)
        let overlap = [pieces[0], .init(text: " world!", start: 0.5, end: 2)]
        precondition(LocalModelTranscriptMerger.validatedPieces(overlap, text: "Hello, world!", duration: 3) == nil)
        let retained = LocalModelTranscriptMerger.retainedPieces(pieces, raw: "Hello, world!", retained: "world!", duration: 3)
        precondition(retained?.count == 1 && retained?.first?.piece.start == 1.2 && retained?.first?.uncertain == false)
        let partial = LocalModelTranscriptMerger.retainedPieces(pieces, raw: "Hello, world!", retained: "lo, world!", duration: 3)
        precondition(partial?.count == 2 && partial?.first?.piece.text == "lo," && partial?.first?.uncertain == true && partial?.last?.uncertain == false)
        precondition(LocalModelTranscriptMerger.retainedPieces(pieces, raw: "Hello, world!", retained: "other world!", duration: 3) == nil)
        let padded = [LocalModelTranscriptMerger.TimedPiece(text: "Hello", start: 0, end: 3.12)]
        precondition(LocalModelTranscriptMerger.retainedPieces(padded, raw: "Hello", retained: "Hello", duration: 3)?.first?.uncertain == true)
        let excessive = [LocalModelTranscriptMerger.TimedPiece(text: "Hello", start: 0, end: 3.26)]
        precondition(LocalModelTranscriptMerger.retainedPieces(excessive, raw: "Hello", retained: "Hello", duration: 3) == nil)
        print("Transcript seam checks passed")
    }
}
