import Foundation

/// A snapshot is carried with each generation, independent of later library edits.
nonisolated struct NotePromptTemplate: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var symbol: String
    var prompt: String

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && name.count <= 100 && !symbol.isEmpty && symbol.count <= 150
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && prompt.count <= 12_000
    }

    static let builtIns: [Self] = [
        .init(id: UUID(uuidString: "57F2BB4C-3B9A-4F41-A4DF-6CB0B2140001")!, name: "1:1", symbol: "person.2",
              prompt: "Summarize this one-on-one. Capture key topics, feedback, decisions, and next steps. List action items with owners when stated. Use only details from the transcript."),
        .init(id: UUID(uuidString: "57F2BB4C-3B9A-4F41-A4DF-6CB0B2140002")!, name: "Daily standup", symbol: "list.bullet",
              prompt: "Summarize updates by person. Capture progress, plans, and blockers. End with agreed action items and owners when stated. Do not invent missing details."),
        .init(id: UUID(uuidString: "57F2BB4C-3B9A-4F41-A4DF-6CB0B2140003")!, name: "Interview call", symbol: "mic",
              prompt: "Create structured interview notes from the transcript. Summarize the candidate’s experience, answers, examples, and open questions. Capture next steps. Keep observations grounded in what was said; do not infer qualifications or make a hiring recommendation.")
    ]
}

nonisolated struct NoteEvidenceInput: Codable, Equatable, Sendable {
    let segmentID: UUID
    let text: String
    let originalRange: AudioRange?
    var speaker: String? = nil
}
nonisolated struct NoteGenerationRequest: Codable, Equatable, Sendable {
    let transcriptRevisionID: UUID
    let transcriptText: String
    let segments: [NoteEvidenceInput]
    var template: NotePromptTemplate? = nil

    var transcriptInput: Self {
        var copy = self
        copy.template = nil
        return copy
    }
}
nonisolated struct NoteEvidenceReference: Codable, Equatable, Sendable {
    let segmentID: UUID
    let quote: String
}
nonisolated struct NoteDraftItem: Codable, Equatable, Sendable {
    var text: String
    let evidence: [NoteEvidenceReference]
}
nonisolated struct NoteDraftAction: Codable, Equatable, Sendable {
    var text: String
    var owner: String?
    var dueDate: String?
    let evidence: [NoteEvidenceReference]
    var isCompleted: Bool? = nil
}
nonisolated struct NoteDraft: Codable, Equatable, Sendable {
    var summary: [NoteDraftItem]
    var decisions: [NoteDraftItem]
    var actions: [NoteDraftAction]
    /// Billing metadata from the HTTP response, never from generated note text.
    var reportedCostUSD: Double? = nil

    var formattedReportedCost: String? {
        guard let cost = reportedCostUSD, cost.isFinite, cost >= 0 else { return nil }
        return NoteCostEstimate.formatUSD(cost)
    }
}
nonisolated struct NoteCostEstimate: Codable, Equatable, Sendable {
    let lowUSD: Double
    let highUSD: Double

    var formattedUSD: String {
        let low = Self.formatUSD(lowUSD)
        let high = Self.formatUSD(highUSD)
        return low == high ? low : "\(low)–\(high)"
    }

    static func formatUSD(_ cost: Double) -> String {
        if cost > 0 && cost < 0.0001 { return "<$0.0001" }
        return cost.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))
            .precision(.fractionLength(2...4)))
    }
}
nonisolated enum NoteGenerationError: Error, Equatable, Sendable {
    case unavailable, invalidInput, contextTooLarge, unauthorized, rateLimited, remoteFailure, invalidResponse, cancelled
    case noUsableProvider, transcriptNeedsUpdate
}
protocol NoteGenerating: Sendable {
    func generate(_ request: NoteGenerationRequest) async throws -> NoteDraft
}
nonisolated struct ProviderHTTPResponse: Sendable {
    let status: Int
    let data: Data
}
protocol ProviderHTTPClient: Sendable {
    func send(_ request: URLRequest, maxResponseBytes: Int) async throws -> ProviderHTTPResponse
}

extension NoteDraft {
    var clipboardText: String {
        let actionLines = actions.map { action in
            var lines = ["- [\(action.isCompleted == true ? "x" : " ")] \(action.text)"]
            if let owner = action.owner { lines.append("  Owner: \(owner)") }
            if let dueDate = action.dueDate { lines.append("  Due: \(dueDate)") }
            return lines.joined(separator: "\n")
        }
        return [
            ("Summary", summary.map(\.text)),
            ("Decisions", decisions.map(\.text)),
            ("Action Items", actionLines),
        ].compactMap { title, items in
            items.isEmpty ? nil : ([title] + items).joined(separator: "\n\n")
        }.joined(separator: "\n\n")
    }
}
