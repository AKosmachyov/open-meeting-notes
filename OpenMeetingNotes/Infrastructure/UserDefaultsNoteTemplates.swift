import Foundation

nonisolated struct NoteTemplateLibrary: Codable, Equatable, Sendable {
    var templates: [NotePromptTemplate]
    var defaultID: UUID

    static let initial = Self(templates: NotePromptTemplate.builtIns, defaultID: NotePromptTemplate.builtIns[0].id)

    var isValid: Bool {
        !templates.isEmpty && templates.count <= 200
            && templates.allSatisfy(\.isValid)
            && Set(templates.map(\.id)).count == templates.count
            && templates.contains(where: { $0.id == defaultID })
    }
}

@MainActor struct UserDefaultsNoteTemplates {
    static let key = "aiNoteTemplates.v1"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() throws -> NoteTemplateLibrary {
        guard let stored = defaults.object(forKey: Self.key) else { return .initial }
        guard let data = stored as? Data else { throw NoteGenerationError.invalidInput }
        let library = try JSONDecoder().decode(NoteTemplateLibrary.self, from: data)
        guard library.isValid else { throw NoteGenerationError.invalidInput }
        return library
    }

    func save(_ library: NoteTemplateLibrary) throws {
        guard library.isValid else { throw NoteGenerationError.invalidInput }
        defaults.set(try JSONEncoder().encode(library), forKey: Self.key)
    }
}
