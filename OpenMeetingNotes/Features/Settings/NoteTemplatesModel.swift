import Foundation
import Observation

@MainActor @Observable final class NoteTemplatesModel {
    private(set) var library = NoteTemplateLibrary.initial
    private(set) var error: String?
    private(set) var available = false
    private let store: UserDefaultsNoteTemplates

    init(store: UserDefaultsNoteTemplates? = nil) {
        self.store = store ?? UserDefaultsNoteTemplates()
        reload()
    }

    func reload() {
        do {
            library = try store.load()
            available = true
            error = nil
        } catch {
            available = false
            self.error = "Note templates could not be loaded. Your saved templates have not been changed."
        }
    }

    @discardableResult
    func save(_ template: NotePromptTemplate, useAsDefault: Bool) -> Bool {
        guard available, template.isValid else { return false }
        var next = library
        if let index = next.templates.firstIndex(where: { $0.id == template.id }) {
            next.templates[index] = template
        } else {
            next.templates.append(template)
        }
        if useAsDefault { next.defaultID = template.id }
        return persist(next)
    }

    @discardableResult
    func delete(_ id: UUID) -> Bool {
        guard available, library.templates.count > 1 else { return false }
        var next = library
        next.templates.removeAll { $0.id == id }
        if next.defaultID == id { next.defaultID = next.templates[0].id }
        return persist(next)
    }

    private func persist(_ next: NoteTemplateLibrary) -> Bool {
        do {
            try store.save(next)
            library = next
            error = nil
            return true
        } catch {
            self.error = "Note templates could not be saved. Try again."
            return false
        }
    }
}
