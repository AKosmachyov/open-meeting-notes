import AppKit
import SwiftUI

struct NoteTemplateSymbolPicker: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private struct Icon: Identifiable {
        let symbol: String
        let label: String
        let keywords: [String]

        var id: String { symbol }

        init(_ symbol: String, _ label: String? = nil, keywords: [String] = []) {
            self.symbol = symbol
            self.label = label ?? symbol.replacingOccurrences(of: ".", with: " ").capitalized
            self.keywords = keywords
        }

        func matches(_ query: String) -> Bool {
            ([label, symbol] + keywords).contains { Self.searchText($0).contains(query) }
        }

        static func searchText(_ text: String) -> String {
            text.lowercased().split { $0.isWhitespace || $0 == "." || $0 == "-" }.joined(separator: " ")
        }
    }

    private static let recommendedIcons = [
        Icon("doc.text", "Summary", keywords: ["meeting minutes", "recap"]),
        Icon("list.bullet", "Standup", keywords: ["daily standup", "stand-up", "daily updates"]),
        Icon("checklist", "Action items", keywords: ["follow-up", "next steps", "tasks", "to-do"]),
        Icon("checkmark.seal", "Decisions", keywords: ["agreement", "approval"]),
        Icon("questionmark.circle", "Open questions", keywords: ["unresolved", "Q&A"]),
        Icon("exclamationmark.triangle", "Risks and blockers", keywords: ["issues", "concerns"]),
        Icon("text.bubble", "Feedback", keywords: ["customer feedback", "comments"]),
        Icon("lightbulb", "Brainstorming", keywords: ["ideas"]),
        Icon("calendar", "Agenda", keywords: ["schedule", "planning", "recurring review"]),
        Icon("target", "Goals", keywords: ["objectives", "priorities"]),
        Icon("person.2", "1:1", keywords: ["one-on-one", "one to one"]),
        Icon("mic", "Interview", keywords: ["interview call", "candidate", "hiring"]),
        Icon("bubble.left.and.bubble.right", "Discussion", keywords: ["conversation"]),
        Icon("chart.bar", "Metrics", keywords: ["results", "status review"]),
        Icon("note.text", "Notes", keywords: ["general notes"])
    ]

    private static let symbols = [
        "briefcase", "pencil", "graduationcap", "video", "phone",
        "flag", "bookmark", "folder", "shield", "arrow.triangle.branch",
        "person", "person.3", "person.crop.circle", "person.badge.plus",
        "bubble.left", "bubble.right", "quote.bubble",
        "mic.circle", "waveform", "headphones", "ear",
        "calendar.badge.clock", "clock", "timer", "hourglass",
        "building.2", "tray", "archivebox",
        "doc.plaintext", "book", "books.vertical",
        "list.bullet.clipboard", "checkmark.circle",
        "star", "scope",
        "pencil.and.outline", "paintbrush", "wand.and.stars",
        "laptopcomputer", "desktopcomputer", "display", "keyboard", "computermouse",
        "envelope", "paperplane", "network",
        "chart.pie", "chart.line.uptrend.xyaxis", "gauge.with.dots.needle.50percent", "number",
        "gearshape", "wrench.and.screwdriver", "hammer", "puzzlepiece", "shippingbox",
        "heart", "hand.thumbsup", "hands.clap", "hand.raised", "face.smiling",
        "globe", "map", "location", "airplane", "car",
        "bolt", "flame", "leaf", "sun.max", "moon",
        "lock", "key", "bell",
        "link", "paperclip", "tag", "square.stack"
    ]

    private static let catalog = (recommendedIcons + symbols.map { Icon($0) }).filter {
        NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) != nil
    }

    private var matchingIcons: [Icon] {
        let symbolName = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if symbolName.isEmpty {
            if Self.catalog.contains(where: { $0.symbol == selection }) { return Self.catalog }
            var result = Self.catalog
            result.insert(Icon(selection), at: min(Self.recommendedIcons.count, result.count))
            return result
        }

        let query = Icon.searchText(symbolName)
        var result = Self.catalog.filter { !query.isEmpty && $0.matches(query) }
        if let exactMatch = result.firstIndex(where: { $0.symbol == symbolName }) {
            let icon = result.remove(at: exactMatch)
            result.insert(icon, at: 0)
        } else if NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) != nil {
            result.insert(Icon(symbolName), at: 0)
        }
        return result
    }

    var body: some View {
        let icons = matchingIcons
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose an icon")
                .font(.system(size: 23, weight: .bold, design: .serif))
            TextField("Search icons", text: $search)
                .notebookInput()
                .accessibilityLabel("Search icons")
            Text("Try “follow-up” or enter an exact SF Symbol name.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                    ForEach(icons) { icon in
                        Button {
                            selection = icon.symbol
                            dismiss()
                        } label: {
                            Image(systemName: icon.symbol)
                                .font(.system(size: 23))
                                .frame(maxWidth: .infinity).frame(height: 44)
                                .background(selection == icon.symbol ? NotebookStyle.highlight : NotebookStyle.paper.opacity(0.4),
                                            in: RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .topTrailing) {
                                    if selection == icon.symbol {
                                        Image(systemName: "checkmark.circle.fill").font(.caption)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .help(icon.label)
                        .accessibilityLabel(icon.label)
                        .accessibilityAddTraits(selection == icon.symbol ? .isSelected : [])
                    }
                }
                if icons.isEmpty {
                    Text("No matching icons. Try “feedback” or “doc.text”.")
                        .foregroundStyle(.secondary).padding(.vertical)
                }
            }.frame(height: 240)
            Divider()
            Label(Self.catalog.first(where: { $0.symbol == selection })?.label ?? selection,
                  systemImage: selection)
                .font(.caption)
        }
        .padding(18).frame(width: 350)
        .foregroundStyle(NotebookStyle.ink)
        .background(NotebookStyle.paper)
    }
}
