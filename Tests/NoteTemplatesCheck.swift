import Foundation

@main struct NoteTemplatesCheck {
    @MainActor static func main() throws {
        let suite = "dev.openmeetingnotes.testing.templates.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsNoteTemplates(defaults: defaults)
        let model = NoteTemplatesModel(store: store)
        precondition(model.available && model.library.templates.map(\.name) == ["1:1", "Daily standup", "Interview call"])
        let custom = NotePromptTemplate(id: UUID(), name: "Project review", symbol: "briefcase", prompt: "Capture project risks and decisions.")
        precondition(model.save(custom, useAsDefault: true))
        let reloaded = NoteTemplatesModel(store: store)
        precondition(reloaded.library.defaultID == custom.id && reloaded.library.templates.last == custom)
        var edited = custom
        edited.name = "Sprint review"
        edited.symbol = "flag"
        precondition(reloaded.save(edited, useAsDefault: false))
        precondition(reloaded.library.templates.count == 4 && reloaded.library.defaultID == custom.id)
        let stored = try store.load()
        precondition(stored.templates.last == edited)
        var invalid = custom
        invalid.prompt = "  \n "
        precondition(!reloaded.save(invalid, useAsDefault: true))
        invalid.prompt = String(repeating: "a", count: 12_001)
        precondition(!reloaded.save(invalid, useAsDefault: true))
        precondition(reloaded.delete(custom.id))
        precondition(reloaded.library.defaultID == NotePromptTemplate.builtIns[0].id)
        for template in reloaded.library.templates.dropFirst() { precondition(reloaded.delete(template.id)) }
        precondition(!reloaded.delete(reloaded.library.defaultID))
        // Legacy requests and note metadata do not require a template field.
        let legacy = NoteGenerationRequest(transcriptRevisionID: UUID(), transcriptText: "Hello", segments: [])
        let decoded = try JSONDecoder().decode(NoteGenerationRequest.self, from: JSONEncoder().encode(legacy))
        precondition(decoded.template == nil)
        var selected = legacy
        selected.template = custom
        precondition(selected.transcriptInput == legacy)
        defaults.set(Data("corrupt".utf8), forKey: UserDefaultsNoteTemplates.key)
        let broken = NoteTemplatesModel(store: store)
        precondition(!broken.available && broken.error != nil)
        precondition(!broken.save(custom, useAsDefault: true))
        precondition(defaults.data(forKey: UserDefaultsNoteTemplates.key) == Data("corrupt".utf8))
        print("Note template persistence, defaults, deletion, and compatibility checks passed")
    }
}
