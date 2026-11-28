import Foundation

/// Failures that the application can present when rendering an audio export.
nonisolated enum AudioExportError: Error, Equatable {
    case missingAudio, tooLarge, invalidFormat, renderFailed, signalOutOfRange
}
