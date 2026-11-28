import Foundation

/// Distinguishes a power token's current delivery from an earlier delivery
/// whose timeout may still be scheduled after the token was acknowledged.
nonisolated struct SleepAcknowledgementTracker {
    private var pending: [Int: UUID] = [:]

    mutating func begin(_ token: Int) -> UUID? {
        guard pending[token] == nil else { return nil }
        let generation = UUID()
        pending[token] = generation
        return generation
    }

    mutating func drain() -> [Int] {
        let tokens = Array(pending.keys)
        pending.removeAll()
        return tokens
    }

    mutating func finish(_ token: Int, generation: UUID) -> Bool {
        guard pending[token] == generation else { return false }
        pending.removeValue(forKey: token)
        return true
    }
}
