import SwiftUI

/// Reusable selector for app defaults and individual meetings.
struct LanguageSelector: View {
    var notebookStyle = false
    let selected: [String]
    let update: ([String]) -> Void
    @State private var search = ""
    @State private var showingLanguages = false

    // A single entry per language, independent of regional locale variants.
    private static let choices: [(name: String, nativeName: String, tag: String)] = {
        let codes = "af am ar as az ba be bg bn bo br bs ca cs cy da de el en es et eu fa fi fo fr gl gu ha haw he hi hr ht hu hy id is it ja jw ka kk km kn ko la lb ln lo lt lv mg mi mk ml mn mr ms mt my ne nl nn no oc pa pl ps pt ro ru sa sd si sk sl sn so sq sr su sv sw ta te tg th tk tl tr tt uk ur uz vi yi yo zh yue ga".split(separator: " ")
        let english = Locale(identifier: "en")
        return codes.compactMap { code in
            let tag = String(code)
            guard let name = english.localizedString(forLanguageCode: tag) else { return nil }
            let nativeName = Locale(identifier: tag).localizedString(forLanguageCode: tag) ?? name
            return (name, nativeName, tag)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }()

    nonisolated private static func languageCode(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-").split(separator: "-").first.map(String.init)?.lowercased() ?? identifier.lowercased()
    }

    nonisolated static func displayName(_ identifier: String) -> String {
        let code = languageCode(identifier)
        return Locale.current.localizedString(forLanguageCode: code) ?? identifier
    }

    private var availableChoices: [(name: String, nativeName: String, tag: String)] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedCodes = Set(selected.map(Self.languageCode))
        return Self.choices.filter { choice in
            !selectedCodes.contains(choice.tag) &&
            (query.isEmpty || choice.name.localizedCaseInsensitiveContains(query) || choice.nativeName.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        if notebookStyle {
            notebookSelector
        } else {
            standardSelector
        }
    }

    private var standardSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if selected.isEmpty {
                        Text("Automatic (Apple Speech uses system language)").foregroundStyle(.secondary)
                    }
                    ForEach(selected, id: \.self) { value in
                        HStack(spacing: 6) {
                            Text(Self.displayName(value))
                            Button {
                                update(selected.filter { $0 != value })
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(Self.displayName(value))")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    }
                    Button {
                        search = ""
                        showingLanguages = true
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityLabel("Add language")
                    .disabled(selected.count >= 10)
                    .popover(isPresented: $showingLanguages, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 0) {
                            TextField("Search languages", text: $search)
                                .notebookInput()
                                .padding(8)
                            Divider()
                            if availableChoices.isEmpty {
                                Text("No languages found").foregroundStyle(.secondary).padding()
                            } else {
                                ScrollView {
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        ForEach(availableChoices, id: \.tag) { choice in
                                            Button {
                                                if let preferences = try? LanguagePreferences(selected + [choice.tag]) {
                                                    update(preferences.identifiers)
                                                    showingLanguages = false
                                                }
                                            } label: {
                                                HStack(spacing: 10) {
                                                    Text(choice.nativeName)
                                                    if choice.nativeName.localizedCaseInsensitiveCompare(choice.name) != .orderedSame {
                                                        Text(choice.name).foregroundStyle(.secondary)
                                                    }
                                                    Spacer()
                                                }
                                                .contentShape(Rectangle())
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 7)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(width: 320, height: 300)
                    }
                }
            }
            if selected.count >= 10 {
                Text("You can select up to 10 languages.").font(.caption).foregroundStyle(.secondary)
            }
            Text("Apple Speech uses the first selected language. Other models may detect multiple languages; hints do not restrict recognition.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var notebookChoices: [(name: String, nativeName: String, tag: String)] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let featured = ["en", "es", "fr", "de", "uk"]
        return Self.choices.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) ||
                $0.nativeName.localizedCaseInsensitiveContains(query) || $0.tag.localizedCaseInsensitiveContains(query)
        }.sorted {
            let left = featured.firstIndex(of: $0.tag) ?? featured.count
            let right = featured.firstIndex(of: $1.tag) ?? featured.count
            return left == right ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : left < right
        }
    }

    private var notebookSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                search = ""
                showingLanguages = true
            } label: {
                HStack {
                    Image(systemName: "globe")
                    Text(selected.isEmpty ? "Automatic (system language)" : selected.map(Self.displayName).joined(separator: ", "))
                        .lineLimit(2)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(NotebookStyle.paper.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(NotebookStyle.edge.opacity(0.65)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Meeting languages")
            .accessibilityValue(selected.isEmpty ? "Automatic" : selected.map(Self.displayName).joined(separator: ", "))
            .popover(isPresented: $showingLanguages, arrowEdge: .bottom) {
                VStack(spacing: 0) {
                    HStack(spacing: 9) {
                        Image(systemName: "magnifyingglass").foregroundStyle(NotebookStyle.ink.opacity(0.65))
                        TextField("Search languages", text: $search)
                            .notebookInput().accessibilityLabel("Search languages")
                    }
                    .padding(10)
                    .padding(12)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if notebookChoices.isEmpty {
                                Text("No languages found").foregroundStyle(.secondary).padding(20)
                            }
                            ForEach(notebookChoices, id: \.tag) { choice in
                                let isSelected = selected.contains { Self.languageCode($0) == choice.tag }
                                Button {
                                    if isSelected {
                                        update(selected.filter { Self.languageCode($0) != choice.tag })
                                    } else if let preferences = try? LanguagePreferences(selected + [choice.tag]) {
                                        update(preferences.identifiers)
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(choice.nativeName.localizedCapitalized).font(.system(size: 20, weight: .bold, design: .serif))
                                        Text("— " + choice.name).font(.system(size: 17)).foregroundStyle(NotebookStyle.ink.opacity(0.75))
                                        Spacer(minLength: 5)
                                        if isSelected {
                                            Image(systemName: "checkmark").fontWeight(.bold).foregroundStyle(Color(red: 0.29, green: 0.49, blue: 0.08))
                                        }
                                    }
                                    .padding(.horizontal, 16).padding(.vertical, 10)
                                    .contentShape(Rectangle())
                                    .background(isSelected ? NotebookStyle.highlight.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                                .disabled(!isSelected && selected.count >= 10)
                                .accessibilityLabel(choice.name)
                                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                                Divider().overlay(NotebookStyle.edge.opacity(0.25)).padding(.horizontal, 5)
                            }
                        }.padding(.horizontal, 10)
                    }
                    if selected.count >= 10 {
                        Text("You can select up to 10 languages.").font(.caption).padding(.top, 8)
                    }
                    HStack {
                        Spacer()
                        Button("Done") { showingLanguages = false }.buttonStyle(MeetingSettingsDoneStyle())
                    }.padding(14)
                }
                .frame(width: 400, height: 365)
                .background(NotebookStyle.paper)
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(NotebookStyle.edge.opacity(0.7)).padding(1))
                .foregroundStyle(NotebookStyle.ink)
                .preferredColorScheme(.light)
            }
            Text("Apple Speech uses the first selected language. Other models may detect multiple languages.")
                .font(.system(size: 12)).foregroundStyle(NotebookStyle.ink.opacity(0.7))
        }
    }

}
