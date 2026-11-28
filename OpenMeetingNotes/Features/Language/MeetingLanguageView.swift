import SwiftUI

struct MeetingLanguageView: View {
    let model: MeetingLanguageModel
    var body: some View {
        Section("Meeting languages") {
            Toggle("Use app language defaults", isOn: Binding(get: { model.usesDefaults }, set: { value in Task { await model.setUsesDefaults(value) } }))
                .disabled(model.saving)
            if model.usesDefaults {
                Text(model.selected.isEmpty ? "System language" : model.selected.joined(separator: ", ")).foregroundStyle(.secondary)
            } else {
                LanguageSelector(selected: model.selected) { values in Task { await model.update(values) } }
                    .disabled(model.saving)
            }
            LanguageAvailabilityView(value: model.availability)
            if model.error { Text("Meeting languages could not be saved.").foregroundStyle(.red) }
        }
        .task { await model.load() }
    }
}

struct LanguageAvailabilityView: View {
    let value: LanguageAvailability?
    var body: some View {
        switch value {
        case .missingAssets: Text("Some Apple Speech language assets are not installed for file or live processing.").foregroundStyle(.orange)
        case .unsupported: Text("Apple Speech does not support this language on this Mac.").foregroundStyle(.orange)
        case .unavailable: Text("Apple Speech is unavailable on this Mac.").foregroundStyle(.orange)
        case .tooMany: Text("Apple Speech uses the first selected language, or the system language when none is selected.").foregroundStyle(.orange)
        case .ready: Text("Apple Speech may still recognize words outside the selected language.").font(.caption).foregroundStyle(.secondary)
        case nil: ProgressView("Checking language support")
        }
    }
}
