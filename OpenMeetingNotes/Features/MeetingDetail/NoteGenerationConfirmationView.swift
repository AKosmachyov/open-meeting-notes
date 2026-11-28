import SwiftUI

struct NoteGenerationConfirmationView: View {
    let options: NoteGenerationOptions
    let hasPreviousNotes: Bool
    let generate: (PreparedNoteGeneration) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var templates = NoteTemplatesModel()
    @State private var selectedID: UUID?
    @State private var selectedProviderID: UUID?

    private var selected: NotePromptTemplate? {
        templates.library.templates.first { $0.id == (selectedID ?? templates.library.defaultID) }
    }

    private var providerID: UUID? { selectedProviderID ?? options.defaultProviderID }

    private var provider: ProviderConfiguration? {
        options.providers.first { $0.id == providerID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Generate AI notes")
                .font(.system(size: 29, weight: .bold, design: .serif))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let error = templates.error {
                        Text(error).foregroundStyle(.red)
                        Button("Retry loading templates") { templates.reload() }
                    }
                    Text("Template").font(.headline)
                    Picker("Template", selection: Binding(
                        get: { selectedID ?? templates.library.defaultID },
                        set: { selectedID = $0 }
                    )) {
                        ForEach(templates.library.templates) { template in
                            Label(template.name, systemImage: template.symbol).tag(template.id)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .disabled(!templates.available)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("AI notes template")
                    if let selected {
                        ScrollView {
                            Text(selected.prompt).font(.system(size: 15))
                                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        }
                        .frame(maxHeight: 140)
                        .padding(12)
                        .background(NotebookStyle.highlight.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))
                    }
                    Divider().overlay(NotebookStyle.edge.opacity(0.3))
                    Picker("Provider", selection: Binding(
                        get: { providerID },
                        set: { selectedProviderID = $0 }
                    )) {
                        if options.defaultProviderID == nil {
                            Text("Choose a provider").tag(nil as UUID?)
                        }
                        ForEach(options.providers) { provider in
                            Text("\(provider.name) · \(provider.model)").tag(Optional(provider.id))
                        }
                    }
                    .pickerStyle(.menu)
                    if let provider {
                        LabeledContent("API", value: provider.kind == .claude ? "Claude" : "OpenAI-compatible")
                        LabeledContent("Model", value: provider.model)
                        let estimate = options.selecting(provider, template: selected).costEstimate
                        LabeledContent("Estimated cost", value: estimate?.formattedUSD ?? "Unavailable")
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("ai-notes-estimated-cost")
                        if estimate != nil {
                            Text("USD estimate using standard rates and 500–2,000 output tokens. Actual usage may vary.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        DisclosureGroup("Transcript sharing details") {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Destination: \((try? ProviderEndpoint.url(provider, path: provider.kind == .claude ? "messages" : "chat/completions").absoluteString) ?? provider.baseURL.absoluteString)")
                                    .textSelection(.enabled)
                                Text("The current transcript text and its segment IDs and available times will be sent (\(options.request.transcriptText.count) characters, \(options.request.segments.count) segments), along with the selected prompt. No audio is sent.")
                            }.font(.caption).padding(.top, 6)
                        }
                        Text("Send shares the full saved transcript with this provider. Audio trims affect playback. No audio is sent.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if hasPreviousNotes {
                        Text("New notes replace the current notes after generation succeeds.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .buttonStyle(MeetingSettingsSecondaryStyle(fontSize: 15))
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Send transcript & generate") {
                    guard let provider, let selected, selected.isValid, templates.available else { return }
                    generate(options.selecting(provider, template: selected))
                    dismiss()
                }
                .buttonStyle(MeetingSettingsDoneStyle(fontSize: 15, horizontalPadding: 18))
                .disabled(provider == nil || !templates.available || selected?.isValid != true)
            }
        }
        .padding(26).frame(width: 580, height: 590)
        .foregroundStyle(NotebookStyle.ink).background(NotebookStyle.paper)
        .preferredColorScheme(.light)
    }
}
