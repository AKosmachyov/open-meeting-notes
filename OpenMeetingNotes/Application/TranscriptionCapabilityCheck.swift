import Foundation

/// Evaluates advertised capabilities without importing any engine-specific type.
nonisolated struct TranscriptionCapabilityCheck {
    /// Local models may auto-detect several supported languages without
    /// enforcing hints. Do not arbitrarily select one from a set.
    static func validateLocalHints(_ hints: Set<String>, supported: [String]) throws {
        guard hints.allSatisfy({ hint in supported.contains { languageMatches(hint, supported: $0) } }) else {
            throw TranscriptionError.unsupportedLanguage
        }
    }
    static func languageMatches(_ hint: String, supported: String) -> Bool {
        if supported.caseInsensitiveCompare(hint) == .orderedSame { return true }
        // A language-only selection matches a model advertising a variant of
        // that language, and a language-only capability covers its variants.
        // Two different specific locales remain distinct.
        let hintParts = hint.replacingOccurrences(of: "_", with: "-").split(separator: "-")
        let supportedParts = supported.replacingOccurrences(of: "_", with: "-").split(separator: "-")
        guard let hintLanguage = hintParts.first, let supportedLanguage = supportedParts.first,
              hintParts.count == 1 || supportedParts.count == 1 else { return false }
        return hintLanguage.caseInsensitiveCompare(supportedLanguage) == .orderedSame
    }
    static func localRuntimeLanguage(_ hints: Set<String>, automaticallyDetects: Bool) -> String? {
        guard !automaticallyDetects, hints.count == 1, let only = hints.first else { return nil }
        return only.split(separator: "-").first.map { String($0).lowercased() }
    }
    enum Warning: Equatable, Sendable { case languageHintsNotEnforced, languageSupportUnknown, offlineUnknown }
    struct Result: Equatable, Sendable {
        let warnings: [Warning]
    }
    static func evaluate(_ capabilities: TranscriptionCapabilities, mode: TranscriptionMode,
                         options: TranscriptionOptions) throws -> Result {
        switch capabilities.availability {
        case .available: break
        case .permissionRequired: throw TranscriptionError.permissionRequired
        case .assetsMissing: throw TranscriptionError.assetsMissing
        case .unavailable: throw TranscriptionError.unavailable
        }
        guard capabilities.modes.contains(mode) else { throw TranscriptionError.unsupportedMode }
        var warnings: [Warning] = []
        if !options.languageHints.isEmpty {
            switch capabilities.languages {
            case .any: break
            case .known(let supported):
                guard options.languageHints.allSatisfy({ hint in supported.contains { languageMatches(hint, supported: $0) } }) else { throw TranscriptionError.unsupportedLanguage }
            case .unknown: warnings.append(.languageSupportUnknown)
            }
            switch capabilities.languageRestriction {
            case .enforced: break
            case .hintOnly, .unsupported:
                if options.requireLanguageRestriction { throw TranscriptionError.languageRestrictionUnsupported }
                warnings.append(.languageHintsNotEnforced)
            }
        }
        if capabilities.worksOffline == nil { warnings.append(.offlineUnknown) }
        return Result(warnings: warnings)
    }
}
