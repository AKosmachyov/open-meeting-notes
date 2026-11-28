import SwiftUI

struct ProviderSettingsView: View {
    @State var model: ProviderSettingsModel
    var visualScale: CGFloat = 1
    @State private var editing: ProviderConfiguration?
    @State private var deleting: ProviderConfiguration?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Providers").font(
                            .system(
                                size: 34 * visualScale,
                                weight: .bold,
                                design: .serif
                            )
                        )
                        Text(
                            "Configure optional remote providers for transcription and notes."
                        ).font(.system(size: 15 * visualScale))
                    }
                    Spacer(minLength: 10)
                    Button {
                        editing = newProvider(.openAICompatible)
                    } label: {
                        Label("Add provider", systemImage: "plus.circle")
                    }
                    .buttonStyle(NotebookButtonStyle()).disabled(model.busy)
                }.padding(.bottom, 22 * visualScale)
                divider
                providerInfo(
                    symbol: "laptopcomputer",
                    title: "Local Transcription (On Device)",
                    description:
                        "Transcribes audio on your Mac using local models. Your audio and transcript stay on this device."
                )
                divider
                providerInfo(
                    symbol: "cloud",
                    title: "Optional Providers (Remote)",
                    description:
                        "Use a provider for transcription and/or notes."
                )
                divider
                providerRow(
                    kind: .openAICompatible,
                    title: "OpenAI-compatible",
                    description:
                        "Any OpenAI-compatible service (e.g., OpenAI, Azure OpenAI, etc.).",
                    symbol: "sparkle"
                )
                divider
                providerRow(
                    kind: .claude,
                    title: "Claude",
                    description:
                        "Anthropic Claude for supported remote processing.",
                    symbol: "asterisk"
                )
                divider.padding(.bottom, 20)
                HStack(alignment: .top, spacing: 18) {
                    Image(systemName: "checkmark.shield").font(
                        .system(size: 31 * visualScale)
                    ).frame(width: 45)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Privacy").font(
                            .system(size: 19 * visualScale, weight: .bold)
                        )
                        Text(
                            "Audio is sent only for the selected remote transcription. Transcript text is sent when requesting remote notes. You’ll see a confirmation before submission."
                        ).font(.system(size: 14 * visualScale))
                    }
                }
                if !model.configurations.isEmpty {
                    divider.padding(.vertical, 18 * visualScale)
                    Picker(
                        "Default provider",
                        selection: Binding(
                            get: { model.selectedID },
                            set: { id in Task { await model.select(id) } }
                        )
                    ) {
                        Text("None").tag(nil as UUID?)
                        ForEach(model.configurations) {
                            Text($0.name).tag(Optional($0.id))
                        }
                    }.disabled(model.busy)
                    ForEach(model.configurations) { provider in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(provider.name).font(.headline)
                                Text(
                                    "\(provider.model) · \(provider.baseURL.absoluteString)"
                                ).font(.caption).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button("Edit") { editing = provider }
                            Button("Test") {
                                Task { await model.test(provider) }
                            }
                            Button("Remove", role: .destructive) {
                                deleting = provider
                            }
                        }.padding(.top, 12).disabled(model.busy)
                    }
                }
                if let message = model.message {
                    Text(message).foregroundStyle(.secondary).padding(.top, 12)
                }
            }.padding(.horizontal, 28).padding(.top, 34).padding(.bottom, 25)
        }
        .task { await model.refresh() }
        .sheet(item: $editing) { provider in
            ProviderEditor(
                provider: provider,
                existing: model.configurations.contains {
                    $0.id == provider.id
                },
                settings: model
            ) { config, secret in
                if await model.save(config, secret: secret) {
                    editing = nil
                    return true
                }
                return false
            }
        }
        .confirmationDialog(
            "Remove this provider?",
            isPresented: Binding(
                get: { deleting != nil },
                set: { if !$0 { deleting = nil } }
            ),
            presenting: deleting
        ) { provider in
            Button("Remove \(provider.name)", role: .destructive) {
                Task {
                    await model.remove(provider.id)
                    deleting = nil
                }
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { _ in
            Text("Its stored API key will also be removed from Keychain.")
        }
    }
    private var divider: some View {
        Rectangle().fill(NotebookStyle.edge.opacity(0.4)).frame(height: 1)
    }
    private func providerInfo(
        symbol: String,
        title: String,
        description: String
    ) -> some View {
        HStack(alignment: .top, spacing: 18) {
            Image(systemName: symbol).font(.system(size: 31 * visualScale))
                .frame(width: 45)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 19 * visualScale, weight: .bold))
                Text(description).font(.system(size: 14 * visualScale))
            }
        }.padding(.vertical, 22 * visualScale)
    }
    private func providerRow(
        kind: ProviderKind,
        title: String,
        description: String,
        symbol: String
    ) -> some View {
        HStack(spacing: 18) {
            Image(systemName: symbol).font(.system(size: 30 * visualScale))
                .frame(width: 45)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 19 * visualScale, weight: .bold))
                Text(description).font(.system(size: 14 * visualScale))
            }
            Spacer()
            Button("Configure…") {
                editing = newProvider(kind)
            }.disabled(model.busy)
        }.padding(.vertical, 18 * visualScale)
    }
    private func newProvider(_ kind: ProviderKind) -> ProviderConfiguration {
        ProviderConfiguration(
            id: UUID(),
            name: "",
            kind: kind,
            baseURL: kind.defaultBaseURL,
            model: kind.defaultModel,
            credentialID: UUID()
        )
    }

}
private struct ProviderEditor: View {
    let original: ProviderConfiguration
    let existing: Bool
    let settings: ProviderSettingsModel
    let save: (ProviderConfiguration, String?) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var kind: ProviderKind
    @State private var baseURL: String
    @State private var model: String
    @State private var secret = ""
    @State private var busy = false
    @State private var testing = false
    @State private var feedback: ProviderSettingsModel.ConnectionFeedback?

    init(
        provider: ProviderConfiguration,
        existing: Bool,
        settings: ProviderSettingsModel,
        save: @escaping (ProviderConfiguration, String?) async -> Bool
    ) {
        original = provider
        self.existing = existing
        self.settings = settings
        self.save = save
        _name = State(initialValue: provider.name)
        _kind = State(initialValue: provider.kind)
        _baseURL = State(initialValue: provider.baseURL.absoluteString)
        _model = State(initialValue: provider.model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(existing ? "Edit notes provider" : "Add notes provider")
                    .font(.system(size: 30, weight: .bold, design: .serif))
                    .accessibilityAddTraits(.isHeader)
                Text("Connect a model to turn transcripts into meeting notes.")
                    .foregroundStyle(NotebookStyle.ink.opacity(0.75))
            }
            .padding(.bottom, 16)
            divider
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    field("Provider") {
                        MeetingSettingsModelPicker(
                            title: "Provider",
                            selection: kind,
                            options: [
                                (value: .claude, name: "Claude"),
                                (
                                    value: .openAICompatible,
                                    name: "OpenAI-compatible"
                                ),
                            ]
                        ) {
                            kind = $0
                        }
                    }
                    field("Name") {
                        TextField("e.g. Local notes", text: $name)
                            .notebookInput().accessibilityLabel("Name")
                        helper("Optional; defaults to the model ID.")
                    }
                    field("API base URL") {
                        TextField("https://…/v1", text: $baseURL)
                            .notebookInput().accessibilityLabel("API base URL")
                        helper(
                            "OpenAI-compatible server URLs default to /v1; custom API prefixes are preserved. HTTPS is required except for loopback servers on this Mac."
                        )
                        if baseURL.lowercased().hasPrefix("http://") {
                            Label(
                                "HTTP sends credentials and requests without encryption to the selected local server. HTTP localhost uses 127.0.0.1.",
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(
                                Color(red: 0.57, green: 0.25, blue: 0.04)
                            )
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    field("Model") {
                        TextField("Enter the model ID", text: $model)
                            .notebookInput().accessibilityLabel("Model")
                    }
                    field("API key") {
                        SecureField(
                            existing
                                ? "Leave blank to keep the saved key"
                                : "Optional for local servers",
                            text: $secret
                        )
                        .notebookInput().accessibilityLabel("API key")
                        helper(
                            "Stored securely in Keychain. Keep API keys out of the URL."
                        )
                        if existing {
                            helper(
                                "The saved key remains attached if you change the destination."
                            )
                        }
                    }
                }
                .padding(.vertical, 10)
                .disabled(busy)
            }
            .frame(maxHeight: .infinity)
            divider
            HStack(alignment: .top, spacing: 16) {
                if testing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Testing connection…")
                    }
                } else if let feedback {
                    Label(
                        feedback.message,
                        systemImage: feedback.succeeded
                            ? "checkmark.circle.fill" : "exclamationmark.circle"
                    )
                    .foregroundStyle(
                        feedback.succeeded
                            ? Color(red: 0.29, green: 0.43, blue: 0.12)
                            : Color(red: 0.65, green: 0.18, blue: 0.10)
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("providerConnectionFeedback")
                } else {
                    Text("Test the connection before adding this provider.")
                        .foregroundStyle(NotebookStyle.ink.opacity(0.7))
                }
                Spacer(minLength: 0)
                Button("Test connection") { testConnection() }
                    .buttonStyle(NotebookTextButtonStyle())
                    .fixedSize()
                    .disabled(busy)
            }
            .font(.system(size: 13))
            .padding(.vertical, 16)
            divider
            HStack(spacing: 12) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(MeetingSettingsActionStyle())
                    .keyboardShortcut(.cancelAction)
                Button(existing ? "Save changes" : "Add provider") {
                    saveProvider()
                }
                .buttonStyle(MeetingSettingsDoneStyle())
                .keyboardShortcut(.defaultAction)
            }
            .disabled(busy)
            .padding(.top, 18)
        }
        .padding(28)
        .frame(width: 610, height: 700)
        .font(.system(size: 14))
        .foregroundStyle(NotebookStyle.ink)
        .background(NotebookStyle.paper)
        .preferredColorScheme(.light)
        .interactiveDismissDisabled(busy)
        .onChange(of: name) { feedback = nil }
        .onChange(of: kind) {
            baseURL = kind.defaultBaseURL.absoluteString
            model = kind.defaultModel
            feedback = nil
        }
        .onChange(of: baseURL) { feedback = nil }
        .onChange(of: model) { feedback = nil }
        .onChange(of: secret) { feedback = nil }
    }

    private var divider: some View {
        Rectangle().fill(NotebookStyle.edge.opacity(0.3)).frame(height: 1)
    }

    private func field<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).fontWeight(.semibold)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func helper(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(NotebookStyle.ink.opacity(0.75))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func configuration() -> ProviderConfiguration? {
        guard
            let url = URL(
                string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        else {
            feedback = .init(
                succeeded: false,
                message: "Enter a valid API base URL."
            )
            return nil
        }
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else {
            feedback = .init(
                succeeded: false,
                message: "Enter the model ID served by your provider."
            )
            return nil
        }
        let configuration = ProviderConfiguration(
            id: original.id,
            name: displayName.isEmpty
                ? String(modelID.prefix(100)) : displayName,
            kind: kind,
            baseURL: url,
            model: modelID,
            credentialID: original.credentialID
        )
        do {
            try ProviderEndpoint.validate(configuration)
            return configuration
        } catch {
            feedback = .init(
                succeeded: false,
                message: ProviderSettingsModel.errorMessage(error)
            )
            return nil
        }
    }

    private func testConnection() {
        guard let configuration = configuration() else { return }
        busy = true
        testing = true
        feedback = nil
        Task {
            feedback = await settings.testDraft(
                configuration,
                secret: secret.isEmpty ? nil : secret,
                useSavedSecret: existing
            )
            testing = false
            busy = false
        }
    }

    private func saveProvider() {
        guard let configuration = configuration() else { return }
        busy = true
        Task {
            if await save(configuration, secret.isEmpty ? nil : secret) {
                secret = ""
            } else {
                feedback = .init(
                    succeeded: false,
                    message: settings.message
                        ?? "Could not save the provider. Try again."
                )
            }
            busy = false
        }
    }
}
