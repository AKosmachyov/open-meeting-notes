import Foundation

/// A revision of the active range; original recordings and their original
/// coordinates remain immutable. A nil range means the complete original.
nonisolated struct AudioSelectionRevision: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceAudioRevisionID: UUID
    let range: AudioRange?
    let createdAt: Date
}
nonisolated enum AudioSelectionError: Error, Equatable { case unavailable, invalidRange, staleSelection, activeRecording }
protocol AudioSelectionStore: Sendable {
    func setAudioSelection(meetingID: UUID, expectedSelectionID: UUID?, expectedAudioID: UUID, range: AudioRange?) async throws -> UUID
}
