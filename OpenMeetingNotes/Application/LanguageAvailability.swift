import Foundation

nonisolated enum LanguageAvailability: Equatable, Sendable {
    case ready, missingAssets, unsupported, unavailable, tooMany
}

nonisolated struct AssessLanguageAvailability: Sendable {
    let check: @Sendable (String) async -> LanguageAvailability
    func callAsFunction(_ identifiers: [String], systemLanguage: String) async -> LanguageAvailability {
        return await check(identifiers.first ?? systemLanguage)
    }
}
