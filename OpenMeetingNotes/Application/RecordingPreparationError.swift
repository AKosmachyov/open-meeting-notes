import Foundation

/// Non-sensitive, actionable startup failures exposed to presentation.
enum RecordingPreparationError: Error, Equatable {
    case storageInUse
    case recoveryUnavailable
}
