import SwiftUI

struct SavedPeopleView: View {
    let actions: SavedPeopleActions
    @Environment(\.dismiss) private var dismiss
    @State private var people: [SavedPerson] = []
    @State private var drafts: [UUID: String] = [:]
    @State private var busy = false
    @State private var message: String?
    @State private var forgetting: SavedPerson?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Saved people").font(.title2.bold())
            Text("Voices are stored on this Mac and used after calls. Only names you explicitly assign teach a voice.")
                .font(.callout).foregroundStyle(.secondary)
            if people.isEmpty { Text("Rename a speaker to add a person.").foregroundStyle(.secondary) }
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(people) { person in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                TextField("Name", text: Binding(get: { drafts[person.id] ?? person.name }, set: { drafts[person.id] = $0 }))
                                    .textFieldStyle(.roundedBorder)
                                    .accessibilityLabel("Saved name for \(person.name)")
                                Button("Save name") { perform { try await actions.renamePerson(person.id, drafts[person.id] ?? person.name) } }
                                    .disabled((drafts[person.id] ?? person.name).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (drafts[person.id] ?? person.name).count > 200)
                                Button("Forget voice", role: .destructive) { forgetting = person }
                            }
                            if people.filter({ $0.name == person.name }).count > 1 {
                                Text("Person \(person.id.uuidString.prefix(4))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                    }
                }
            }.frame(maxHeight: 320)
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(24).frame(width: 580).disabled(busy)
        .task { await reload() }
        .confirmationDialog("Forget this person's voice?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { person in
            Button("Forget voice", role: .destructive) {
                forgetting = nil
                perform {
                    try await actions.forgetVoice(person.id)
                    message = "Voice forgotten. Names you assigned remain saved. Rename a speaker to teach this voice again."
                }
            }
            Button("Cancel", role: .cancel) { forgetting = nil }
        } message: { _ in
            Text("Remove all saved voice samples and automatic matches for this person. Names you assigned to recordings remain unchanged.")
        }
    }

    private func reload() async {
        do { people = try await actions.list(); drafts = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) }) }
        catch { message = "Saved people could not be loaded. Try again." }
    }
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; message = nil
        Task {
            do { try await operation(); await reload() }
            catch { message = "The change could not be saved. Try again." }
            busy = false
        }
    }
}
