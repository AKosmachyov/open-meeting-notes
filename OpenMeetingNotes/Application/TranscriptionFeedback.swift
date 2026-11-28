import Foundation

/// A stable presentation state; callers can render it without vendor errors.
nonisolated enum TranscriptionFeedback: Equatable, Sendable {
    case permissionRequired, assetsMissing, unavailable, unsupportedMode
    case unsupportedLanguage, restrictionUnavailable, interrupted, invalidInput, failed, cancelled

    init(_ error: TranscriptionError) {
        switch error {
        case .permissionRequired: self = .permissionRequired
        case .assetsMissing: self = .assetsMissing
        case .unavailable: self = .unavailable
        case .unsupportedMode: self = .unsupportedMode
        case .unsupportedLanguage: self = .unsupportedLanguage
        case .languageRestrictionUnsupported: self = .restrictionUnavailable
        case .interrupted: self = .interrupted
        case .invalidInput: self = .invalidInput
        case .cancelled: self = .cancelled
        case .invalidOutput, .failed: self = .failed
        }
    }
}
