import SwiftUI

struct ModelLibraryView<Preferences: View>: View {
    @State var model: ModelLibraryModel
    var languages: [String] = ["en-US"]
    private let preferences: Preferences
    @State private var search = ""
    @State private var sortBySelectedLanguages = true
    @State private var showBenchmarkHelp = false
    @State private var removal: LocalModelDescriptor?
    @State private var speakerRemoval: DiarizationModelDescriptor?

    init(
        model: ModelLibraryModel,
        languages: [String] = ["en-US"],
        @ViewBuilder preferences: () -> Preferences
    ) {
        self.model = model
        self.languages = languages
        self.preferences = preferences()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                preferences
                TextField("Search models or languages", text: $search).notebookInput()
                Picker("Sort by language support", selection: $sortBySelectedLanguages) {
                    Text("Selected languages first").tag(true)
                    Text("Most languages first").tag(false)
                }.pickerStyle(.segmented)
                Text("Models awaiting app integration are listed for reference. Language coverage comes from the publisher catalog; accuracy grades are separate benchmarks.")
                    .font(.caption).foregroundStyle(.secondary)
                if let error = model.error {
                    HStack {
                        Text(error).foregroundStyle(.red)
                        Button("Try Again") { Task { await model.refresh() } }
                    }
                }
                if let notice = model.notice {
                    Text(notice).foregroundStyle(.secondary)
                }
                if let catalog = model.catalog {
                    transcriptionTable(
                        "After call",
                        mode: .file,
                        models: catalog.models
                    )
                    transcriptionTable(
                        "Live preview during call",
                        mode: .live,
                        models: catalog.models
                    )
                    speakerTable(
                        (catalog.diarizationModels ?? [])
                            + (catalog.speakerIdentityModels ?? []),
                        referenceModels: catalog.models.filter { $0.catalogRole == "diarize" }
                    )
                }
            }.padding(22)
        }
        .task { await model.refresh() }
        .confirmationDialog(
            "Remove this model?",
            isPresented: Binding(
                get: { removal != nil },
                set: { if !$0 { removal = nil } }
            ),
            presenting: removal
        ) { descriptor in
            Button("Remove \(descriptor.name)", role: .destructive) {
                model.remove(descriptor)
                removal = nil
            }
            Button("Cancel", role: .cancel) { removal = nil }
        } message: { _ in
            Text(
                "Any default using it will switch to Apple Speech. Recordings and transcripts remain available."
            )
        }
        .confirmationDialog(
            "Remove this speaker model?",
            isPresented: Binding(
                get: { speakerRemoval != nil },
                set: { if !$0 { speakerRemoval = nil } }
            ),
            presenting: speakerRemoval
        ) { descriptor in
            Button("Remove \(descriptor.name)", role: .destructive) {
                model.remove(descriptor)
                speakerRemoval = nil
            }
            Button("Cancel", role: .cancel) { speakerRemoval = nil }
        } message: { _ in
            Text("Existing recordings and speaker results remain available.")
        }
    }
    private var languageColumns: [String] {
        let tags = languages.isEmpty ? [Locale.current.identifier] : languages
        var seen = Set<String>()
        return tags.map {
            $0.replacingOccurrences(of: "_", with: "-").split(separator: "-")
                .first.map(String.init)?.lowercased() ?? $0
        }.filter { seen.insert($0).inserted }
    }
    private func supports(
        _ descriptor: LocalModelDescriptor,
        _ language: String
    ) -> Bool {
        descriptor.supportsLanguage(language)
    }
    private func languageNames(_ descriptor: LocalModelDescriptor) -> String {
        descriptor.supportedLanguageCodes.map {
            Locale.current.localizedString(forLanguageCode: $0) ?? $0
        }.sorted().joined(separator: ", ")
    }
    private func matches(_ descriptor: LocalModelDescriptor) -> Bool {
        matches(descriptor.name) || (!search.isEmpty && (
            languageNames(descriptor).localizedCaseInsensitiveContains(search)
                || descriptor.languages.contains { $0.localizedCaseInsensitiveContains(search) }
        ))
    }
    private func sortedModels(_ models: [LocalModelDescriptor]) -> [LocalModelDescriptor] {
        LocalModelDescriptor.sortedByLanguageSupport(
            models.filter { matches($0) },
            preferredLanguages: sortBySelectedLanguages ? languageColumns : []
        )
    }
    private func matches(_ name: String) -> Bool {
        search.isEmpty || name.localizedCaseInsensitiveContains(search)
    }
    private func selected(_ mode: TranscriptionMode) -> String? {
        mode == .live ? model.defaults.liveModelID : model.defaults.fileModelID
    }
    private func transcriptionTable(
        _ title: String,
        mode: TranscriptionMode,
        models: [LocalModelDescriptor]
    ) -> some View {
        let rows = sortedModels(models.filter { $0.catalogRole != "diarize" && $0.modes.contains(mode) })
        return VStack(alignment: .leading, spacing: 0) {
            Text("\(title) · \(rows.count) models").font(.headline).padding(.bottom, 9)
            VStack(spacing: 0) {
                header
                if matches("Apple Speech") {
                    HStack(spacing: 10) {
                        selectionButton(
                            selected(mode) == nil,
                            label: "Select Apple Speech"
                        ) { model.choose(nil, mode: mode) }
                        VStack(alignment: .leading) {
                            Text("Apple Speech").font(.headline)
                            Text(model.appleStatus).font(.caption)
                                .foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(languageColumns, id: \.self) { _ in
                            Text("?").frame(width: 40)
                        }
                        Text("—").frame(width: 55)
                        Text("Built in").font(.caption).frame(width: 70)
                        Color.clear.frame(width: 28, height: 1)
                    }.padding(.vertical, 10)
                    Divider()
                }
                ForEach(rows) { descriptor in
                    modelRow(descriptor, mode: mode)
                    Divider()
                }
            }.padding(12).background(
                .black.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 12)
            )
        }
    }
    private var header: some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 28, height: 1)
            Text("MODEL").frame(maxWidth: .infinity, alignment: .leading)
            ForEach(languageColumns, id: \.self) {
                Text($0.uppercased()).frame(width: 40)
            }
            Text("SPEED").frame(width: 55)
            Text("SIZE").frame(width: 70)
            Button {
                showBenchmarkHelp.toggle()
            } label: {
                Image(systemName: "questionmark.circle")
            }
            .buttonStyle(.plain).frame(width: 28).help(
                "About accuracy grades and speed"
            )
            .popover(isPresented: $showBenchmarkHelp) { benchmarkHelp }
        }.font(.caption.bold()).foregroundStyle(.secondary).padding(.bottom, 8)
    }
    private var benchmarkHelp: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Accuracy").font(.headline)
            Text(
                "For each language, the grade reflects word or character error on FLEURS test recordings."
            )
            Text(
                "A: under 5%    B: 5–10%\nC: 10–20%       D: 20–30%\nF: 30% or more"
            )
            Text("Speed").font(.headline).padding(.top, 5)
            Text(
                "Bars show how quickly 30 seconds of audio was processed on the benchmark GPU. Your Mac may differ."
            )
            Text(
                "5 bars: under 1.5 s    4: under 3 s\n3: under 5 s                2: under 10 s\n1: under 20 s               0: 20 s or more"
            )
            Divider()
            Text(
                "? has not been measured. — means the model does not list that language."
            )
        }.font(.callout).frame(width: 340, alignment: .leading).padding(18)
    }
    private func modelRow(
        _ descriptor: LocalModelDescriptor,
        mode: TranscriptionMode?
    ) -> some View {
        let canTranscribe = mode != nil && descriptor.isTranscriptionModel
            && descriptor.integration == .available
        return VStack(spacing: 4) {
            HStack(spacing: 10) {
                if !canTranscribe {
                    Image(systemName: "clock").foregroundStyle(.secondary)
                        .frame(width: 28).help("App integration pending")
                } else if let mode, model.isInstalled(descriptor) {
                    selectionButton(
                        selected(mode) == descriptor.id,
                        label: "Select \(descriptor.name)"
                    ) { model.choose(descriptor.id, mode: mode) }
                } else if model.operation == .download(descriptor.id) {
                    Button {
                        model.cancelDownload()
                    } label: {
                        Image(systemName: "xmark.circle")
                    }.help("Cancel download").frame(width: 28)
                } else if model.isQueued(descriptor.id) {
                    Button {
                        model.cancelQueued(descriptor.id)
                    } label: {
                        Image(systemName: "clock")
                    }.help("Cancel queued download").frame(width: 28)
                } else {
                    Button {
                        model.download(descriptor)
                    } label: {
                        Image(systemName: "arrow.down.circle")
                    }.help("Download \(descriptor.name)").disabled(
                        !model.loaded
                    ).frame(width: 28)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(descriptor.name).font(.headline)
                        Menu {
                            Text(descriptor.quality.description)
                            Text(descriptor.speed.description)
                            Link("License", destination: descriptor.license.url)
                        } label: {
                            Image(systemName: "info.circle")
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                    Text(
                        !canTranscribe ? "App integration pending" : descriptor.modes.contains(.live)
                            ? "Live and after recording" : "After recording"
                    ).font(.caption).foregroundStyle(.secondary)
                    Text(descriptor.supportedLanguageCodes.isEmpty
                         ? "Language coverage unspecified"
                         : "\(descriptor.supportedLanguageCodes.count) languages · \(languageNames(descriptor))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .help(languageNames(descriptor))
                }.frame(maxWidth: .infinity, alignment: .leading)
                if mode != nil {
                    ForEach(languageColumns, id: \.self) { language in
                        let grade =
                            supports(descriptor, language)
                            ? (descriptor.handyBenchmark?.grade(language) ?? "?")
                            : "—"
                        Text(grade).font(.caption.bold()).frame(
                            width: 40,
                            height: 25
                        ).background(
                            grade == "?" || grade == "—"
                                ? .clear : .primary.opacity(0.09),
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .help(
                            descriptor.handyBenchmark?.errors[language].map {
                                "Benchmark: \($0)% error"
                            } ?? "No benchmark available"
                        )
                    }
                    speedBars(descriptor.handyBenchmark?.speedLevel).frame(width: 55)
                }
                Text(
                    ByteCountFormatter.string(
                        fromByteCount: descriptor.artifact.sizeBytes,
                        countStyle: .file
                    )
                ).font(.caption).frame(width: 70)
                if descriptor.isTranscriptionModel
                    && (model.isInstalled(descriptor) || model.hasOlderVersion(descriptor))
                {
                    Button(role: .destructive) {
                        removal = descriptor
                    } label: {
                        Image(systemName: "trash")
                    }.help("Remove \(descriptor.name)").disabled(
                        model.operation != nil
                    ).frame(width: 28)
                } else {
                    Color.clear.frame(width: 28, height: 1)
                }
            }
            if model.operation == .download(descriptor.id) {
                ProgressView(value: model.progress).accessibilityLabel(
                    "Downloading \(descriptor.name)"
                )
            }
        }.buttonStyle(.plain).padding(.vertical, 10)
    }
    private func selectionButton(
        _ selected: Bool,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .font(.title3)
        }
        .buttonStyle(.plain).frame(width: 28).disabled(
            !model.loaded || model.operation != nil
        ).accessibilityLabel(label).accessibilityValue(
            selected ? "Selected" : "Not selected"
        )
    }
    @ViewBuilder private func speedBars(_ level: Int?) -> some View {
        if let level {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<5) { index in
                    RoundedRectangle(cornerRadius: 1).fill(
                        .primary.opacity(index < level ? 0.65 : 0.15)
                    ).frame(width: 4, height: CGFloat(5 + index * 3))
                }
            }
            .help("Benchmark speed: \(level) of 5 bars")
        } else {
            Text("?").foregroundStyle(.secondary).help("Speed not benchmarked")
        }
    }
    private func speakerTable(
        _ models: [DiarizationModelDescriptor],
        referenceModels: [LocalModelDescriptor]
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Speaker detection").font(.headline)
                Spacer()
                Button("Download speaker models") {
                    model.downloadSpeakerModels()
                }
                .disabled(
                    !model.loaded
                        || models.allSatisfy {
                            model.isInstalled($0) || model.isQueued($0.id)
                                || model.operation == .download($0.id)
                        }
                )
            }.padding(.bottom, 9)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Color.clear.frame(width: 28, height: 1)
                    Text("MODEL").frame(
                        maxWidth: .infinity,
                        alignment: .leading
                    )
                    Text("SIZE").frame(width: 70)
                    Color.clear.frame(width: 28, height: 1)
                }.font(.caption.bold()).foregroundStyle(.secondary)
                Divider().padding(.top, 8)
                ForEach(models.filter { matches($0.name) }) { descriptor in
                    HStack(spacing: 10) {
                        Group {
                            if model.operation == .download(descriptor.id) {
                                Button {
                                    model.cancelDownload()
                                } label: {
                                    Image(systemName: "xmark.circle")
                                }.help("Cancel download")
                            } else if model.isQueued(descriptor.id) {
                                Button {
                                    model.cancelQueued(descriptor.id)
                                } label: {
                                    Image(systemName: "clock")
                                }.help("Cancel queued download")
                            } else if !model.isInstalled(descriptor) {
                                Button {
                                    model.download(descriptor)
                                } label: {
                                    Image(systemName: "arrow.down.circle")
                                }.help("Download \(descriptor.name)")
                            } else {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.secondary).help("Installed")
                            }
                        }.frame(width: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(descriptor.name).font(.headline)
                                Menu {
                                    if let metadata = descriptor.metadata {
                                        Text(metadata.quality.description)
                                        Text(metadata.hardware.description)
                                    }
                                    Link(
                                        "Model and license information",
                                        destination: descriptor.license.url
                                    )
                                    Text(descriptor.license.distributionNotes)
                                } label: {
                                    Image(systemName: "info.circle")
                                }.menuStyle(.borderlessButton).fixedSize()
                            }
                            Text(
                                descriptor.runtime.contains("wespeaker")
                                    ? "Compare voices across recurring meetings"
                                    : "Detect speaker turns during and after recording"
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Text(
                            ByteCountFormatter.string(
                                fromByteCount: descriptor.components.reduce(0) {
                                    $0 + $1.artifact.sizeBytes
                                },
                                countStyle: .file
                            )
                        ).font(.caption).frame(width: 70)
                        if model.hasAnyComponent(descriptor) {
                            Button(role: .destructive) {
                                speakerRemoval = descriptor
                            } label: {
                                Image(systemName: "trash")
                            }.disabled(model.operation != nil).frame(width: 28)
                        } else {
                            Color.clear.frame(width: 28, height: 1)
                        }
                    }.buttonStyle(.plain).padding(.vertical, 12)
                    if model.operation == .download(descriptor.id) {
                        ProgressView(value: model.progress)
                    }
                    Divider()
                }
                ForEach(sortedModels(referenceModels)) { descriptor in
                    modelRow(descriptor, mode: nil)
                    Divider()
                }
                Text(
                    "Downloaded models run locally. Community-1 detects speaker turns; use Identify Speakers in a meeting’s tools to process a saved recording. WeSpeaker suggests matches in recurring meetings after you enroll a speaker; confirm each suggested name."
                )
                .font(.caption).foregroundStyle(.secondary).frame(
                    maxWidth: .infinity,
                    alignment: .leading
                ).padding(.top, 8)
            }.padding(12).background(
                .black.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 12)
            )
        }
    }
}

extension ModelLibraryView where Preferences == EmptyView {
    init(model: ModelLibraryModel, languages: [String] = ["en-US"]) {
        self.init(model: model, languages: languages) { EmptyView() }
    }
}
