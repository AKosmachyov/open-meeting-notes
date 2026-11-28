import Foundation
import Observation

@MainActor @Observable final class MeetingLanguageModel {
    private let meetingID: UUID
    private let store: any MeetingLanguageStore
    private let defaults: any LanguagePreferencesStore
    private let assessment: AssessLanguageAvailability
    private let loadMeeting: @Sendable (UUID) async throws -> Meeting?
    private(set) var usesDefaults: Bool
    private(set) var selected: [String]
    private(set) var availability: LanguageAvailability?
    private(set) var saving = false
    private(set) var error = false
    private var generation = 0

    init(meeting: Meeting, store: any MeetingLanguageStore, defaults: any LanguagePreferencesStore,
         assessment: AssessLanguageAvailability, loadMeeting: @escaping @Sendable (UUID) async throws -> Meeting?) {
        meetingID = meeting.id
        self.store = store
        self.defaults = defaults
        self.assessment = assessment
        self.loadMeeting = loadMeeting
        usesDefaults = meeting.preferredLanguages == nil
        selected = meeting.preferredLanguages ?? ((try? defaults.load().identifiers) ?? [])
    }

    func load() async {
        guard !saving else { return }
        saving = true; defer { saving = false }
        do {
            guard let meeting = try await loadMeeting(meetingID) else { throw ProcessingError.meetingNotFound }
            usesDefaults = meeting.preferredLanguages == nil
            selected = try meeting.preferredLanguages ?? defaults.load().identifiers
            error = false
            await refreshAvailability()
        } catch { self.error = true }
    }

    func setUsesDefaults(_ value: Bool) async {
        guard !saving else { return }
        saving = true; defer { saving = false }
        do {
            let selection = value ? nil : (usesDefaults ? try defaults.load().identifiers : selected)
            try await store.setMeetingLanguages(id: meetingID, override: selection)
            usesDefaults = value
            selected = try selection ?? defaults.load().identifiers
            error = false
            await refreshAvailability()
        } catch { self.error = true }
    }

    func update(_ values: [String]) async {
        guard !saving, !usesDefaults else { return }
        saving = true; defer { saving = false }
        do {
            let valid = try LanguagePreferences(values)
            try await store.setMeetingLanguages(id: meetingID, override: valid.identifiers)
            selected = valid.identifiers; error = false
            await refreshAvailability()
        } catch { self.error = true }
    }

    func refreshAvailability() async {
        generation += 1
        let token = generation
        if usesDefaults { selected = (try? defaults.load().identifiers) ?? selected }
        let result = await assessment(selected, systemLanguage: Locale.current.identifier)
        if token == generation { availability = result }
    }
}
