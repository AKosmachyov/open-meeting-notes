import Foundation

/// Empty preferences use the system language. Identifiers are canonical BCP-47
/// tags; unsupported but valid selections remain visible for capability checks.
nonisolated struct LanguagePreferences: Codable, Equatable, Sendable {
    enum ValidationError: Error, Equatable { case invalidIdentifier, tooManyLanguages }
    let identifiers: [String]

    init(_ identifiers: [String]) throws {
        guard identifiers.count <= 10 else { throw ValidationError.tooManyLanguages }
        var seen: Set<String> = []
        var values: [String] = []
        for input in identifiers {
            let tag = input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-")
            let pieces = tag.split(separator: "-", omittingEmptySubsequences: false)
            guard let first = pieces.first, (2...3).contains(first.count),
                  first.unicodeScalars.allSatisfy({ (65...90).contains($0.value) || (97...122).contains($0.value) }),
                  pieces.dropFirst().allSatisfy({ (2...8).contains($0.count) && $0.unicodeScalars.allSatisfy({ (48...57).contains($0.value) || (65...90).contains($0.value) || (97...122).contains($0.value) }) }) else { throw ValidationError.invalidIdentifier }
            let canonical = Locale(identifier: tag).identifier(.bcp47)
            guard seen.insert(canonical.lowercased()).inserted else { continue }
            values.append(canonical)
        }
        self.identifiers = values
    }

    static func effective(meetingOverride: [String]?, defaults: LanguagePreferences) throws -> LanguagePreferences {
        try meetingOverride.map(LanguagePreferences.init) ?? defaults
    }
}

@MainActor protocol LanguagePreferencesStore {
    func load() throws -> LanguagePreferences
    func save(_ preferences: LanguagePreferences) throws
}

protocol MeetingLanguageStore: Sendable {
    func setMeetingLanguages(id: UUID, override: [String]?) async throws
}

/// User-supplied recognition hints, one phrase per line.
nonisolated enum TranscriptionVocabulary {
    static let defaultsKey = "transcriptionVocabulary"

    static func terms(in text: String) -> [String] {
        var seen: Set<String> = []
        return text.components(separatedBy: .newlines).compactMap { line in
            let term = line.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
            return term
        }
    }

    static func load() -> [String] {
        terms(in: UserDefaults.standard.string(forKey: defaultsKey) ?? "")
    }
}
