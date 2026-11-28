import Foundation

@MainActor struct UserDefaultsTranscriptionDefaults: TranscriptionDefaultsStore {
    private let defaults: UserDefaults
    private let key = "transcriptionDefaults.v1"
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    func load() throws -> TranscriptionDefaults {
        guard let data = defaults.data(forKey: key) else { return .appleSpeech }
        return try JSONDecoder().decode(TranscriptionDefaults.self, from: data)
    }
    func save(_ value: TranscriptionDefaults) throws {
        defaults.set(try JSONEncoder().encode(value), forKey: key)
    }
}
