import Foundation

@MainActor struct UserDefaultsLanguagePreferences: LanguagePreferencesStore {
    private let defaults: UserDefaults
    private let key = "preferredMeetingLanguages.v1"
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    func load() throws -> LanguagePreferences {
        guard let data = defaults.data(forKey: key) else { return try LanguagePreferences([]) }
        let saved = try JSONDecoder().decode([String].self, from: data)
        return try LanguagePreferences(saved)
    }
    func save(_ preferences: LanguagePreferences) throws {
        defaults.set(try JSONEncoder().encode(preferences.identifiers), forKey: key)
    }
}
