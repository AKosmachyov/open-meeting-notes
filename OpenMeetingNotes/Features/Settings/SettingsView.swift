import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TranscriptionVocabulary.defaultsKey) private var vocabulary = ""
    @State var model: LanguagePreferencesModel
    @State var library: ModelLibraryModel
    @State var providers: ProviderSettingsModel? = nil
    private enum SettingsSection: String, CaseIterable, Identifiable {
        case transcription = "Transcription"
        case providers = "Providers"
        case aiNotes = "AI Notes"
        case general = "General"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .transcription: "quote.opening"
            case .providers: "cloud"
            case .aiNotes: "doc.text"
            case .general: "gearshape"
            }
        }
    }
    @State private var selection: SettingsSection = .transcription
    var body: some View {
        VStack(spacing: 0) {
            SettingsPanelHeader(title: "App Settings")
            HStack(spacing: 8) {
                ForEach(SettingsSection.allCases) { section in
                    if section != .providers || providers != nil {
                        Button {
                            selection = section
                        } label: {
                            Label(section.rawValue, systemImage: section.symbol)
                                .font(
                                    .system(
                                        size: 21,
                                        weight: selection == section
                                            ? .bold : .regular,
                                        design: .serif
                                    )
                                )
                                .frame(maxWidth: .infinity).padding(
                                    .vertical,
                                    13
                                )
                                .background(
                                    selection == section
                                        ? NotebookStyle.highlight : .clear,
                                    in: RoundedRectangle(cornerRadius: 12)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(
                            selection == section ? .isSelected : []
                        )
                    }
                }
            }
            .padding(6)
            .background(
                NotebookStyle.paper.opacity(0.5),
                in: RoundedRectangle(cornerRadius: 16)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16).stroke(
                    NotebookStyle.edge.opacity(0.45)
                )
            )
            .padding(.horizontal, 30).padding(.top, 18).padding(.bottom, 12)
            VStack(alignment: .leading, spacing: 0) {
                if selection != .providers {
                    Text(selection.rawValue)
                        .font(.system(size: 33, weight: .bold, design: .serif))
                        .padding(.horizontal, 22).padding(.top, 12)
                }
                switch selection {
                case .transcription:
                    ModelLibraryView(model: library, languages: model.selected)
                    {
                        transcriptionPreferences
                    }
                case .providers:
                    if let providers { ProviderSettingsView(model: providers) }
                case .general:
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Open Meeting Notes").font(.title2.bold())
                        Text(
                            "Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")"
                        )
                        Text(
                            "Record meetings, transcribe locally, and keep your notes together."
                        ).foregroundStyle(.secondary)
                        Spacer()
                    }.padding(22)
                case .aiNotes:
                    NoteTemplatesView()
                }
            }
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .topLeading
            )
            .padding(.horizontal, 14)
            Divider().overlay(NotebookStyle.edge.opacity(0.4)).padding(
                .horizontal,
                12
            )
            HStack {
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(
                    MeetingSettingsDoneStyle()
                )
            }.padding(.horizontal, 32).padding(.vertical, 18)
        }
        .padding(7)
        .background { SettingsPanelBackground() }
        .background(SettingsWindowSurface(activate: true))
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .containerBackground(NotebookStyle.leather, for: .window)
        .toolbarVisibility(.hidden, for: .windowToolbar)
        .foregroundStyle(NotebookStyle.ink).preferredColorScheme(.light)
        .frame(
            minWidth: 1000,
            idealWidth: 1200,
            minHeight: 700,
            idealHeight: 850
        )
        // Let the custom header occupy the hidden native title bar's space.
        .ignoresSafeArea(.container, edges: .top)
    }

    private var transcriptionPreferences: some View {
        HStack(alignment: .top, spacing: 18) {
            MeetingSettingsCard(
                title: "Language override",
                subtitle: "Defaults for new recordings",
                symbol: "globe"
            ) {
                LanguageSelector(selected: model.selected, update: model.update)
                if model.error {
                    Text("Language preferences could not be saved or loaded.")
                        .foregroundStyle(.red)
                }
            }
            MeetingSettingsCard(
                title: "Custom vocabulary",
                subtitle: "One name or term per line",
                symbol: "quote.opening"
            ) {
                Text(
                    "Add names and terms, one per line, such as company names, Swift, Kubernetes, or MCP."
                )
                .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $vocabulary)
                    .font(.body).frame(height: 100)
                    .notebookInput()
                    .accessibilityLabel("Custom transcription vocabulary")
                Text(
                    "Used as hints by Apple Speech for new live and recorded transcriptions, and by Whisper for recorded transcriptions. Other models and providers do not use these terms. Hints may not always be recognized."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

}

#if DEBUG
    #Preview {
        SettingsView(
            model: LanguagePreferencesModel(
                store: PreviewLanguageDefaults(),
                assessment: AssessLanguageAvailability(check: { _ in .ready })
            ),
            library: makePreviewLibrary()
        )
    }

    @MainActor
    private final class PreviewLanguageDefaults: LanguagePreferencesStore {
        private var value = try! LanguagePreferences([])
        func load() throws -> LanguagePreferences { value }
        func save(_ value: LanguagePreferences) throws { self.value = value }
    }
    @MainActor private final class PreviewModelAssets: ModelLibraryAssets {
        func inventory() async throws -> ModelInventory { .empty }
        func install(
            _ descriptor: LocalModelDescriptor,
            progress: @escaping @Sendable (Int64, Int64) async -> Void
        ) async throws {}
        func remove(modelID: String) async throws {}
    }
    @MainActor private final class PreviewDefaults: TranscriptionDefaultsStore {
        private var value = TranscriptionDefaults.appleSpeech
        func load() throws -> TranscriptionDefaults { value }
        func save(_ value: TranscriptionDefaults) throws { self.value = value }
    }
    @MainActor private func makePreviewLibrary() -> ModelLibraryModel {
        ModelLibraryModel(
            catalog: {
                guard
                    let url = Bundle.main.url(
                        forResource: "model-catalog",
                        withExtension: "json"
                    )
                else { throw CatalogError.invalidCatalog }
                return try JSONDecoder().decode(
                    ModelCatalog.self,
                    from: Data(contentsOf: url)
                )
            },
            assets: PreviewModelAssets(),
            store: PreviewDefaults(),
            appleAssessment: { "ready" }
        )
    }
#endif
