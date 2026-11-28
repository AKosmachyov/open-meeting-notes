import Foundation
import Observation

@MainActor @Observable final class LanguagePreferencesModel {
    private let store: any LanguagePreferencesStore
    private let assessment: AssessLanguageAvailability
    private(set) var selected: [String] = []
    private(set) var error = false
    private(set) var availability: LanguageAvailability?
    private var generation = 0

    init(store: any LanguagePreferencesStore, assessment: AssessLanguageAvailability) {
        self.store = store
        self.assessment = assessment
        do { selected = try store.load().identifiers } catch { self.error = true }
    }

    func refreshAvailability() async {
        generation += 1
        let token = generation
        let result = await assessment(selected, systemLanguage: Locale.current.identifier)
        if token == generation { availability = result }
    }

    func update(_ identifiers: [String]) {
        do {
            let preferences = try LanguagePreferences(identifiers)
            try store.save(preferences)
            selected = preferences.identifiers
            error = false
        } catch { self.error = true }
    }
}
