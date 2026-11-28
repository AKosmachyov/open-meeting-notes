import Foundation
import Speech

/// Read-only inspection; this does not install models or request permissions.
nonisolated struct AppleSpeechAssets: Sendable {
    enum State: Equatable, Sendable {
        case ready(localeIdentifier: String)
        case assetsMissing(localeIdentifier: String)
        case unsupportedLanguage
        case unavailable
    }

    func supportedLanguageIdentifiers() async -> Set<String> {
        guard SpeechTranscriber.isAvailable else { return [] }
        return Set(await SpeechTranscriber.supportedLocales.map(\.identifier))
    }

    func inspect(localeIdentifier: String, mode: TranscriptionMode = .file)
        async -> State
    {
        guard SpeechTranscriber.isAvailable else { return .unavailable }
        guard
            let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: localeIdentifier)
            )
        else {
            return .unsupportedLanguage
        }
        let preset: SpeechTranscriber.Preset =
            mode == .live
            ? .timeIndexedProgressiveTranscription
            : .timeIndexedTranscriptionWithAlternatives
        let transcriber = SpeechTranscriber(locale: locale, preset: preset)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return .ready(localeIdentifier: locale.identifier)
        case .supported, .downloading:
            return .assetsMissing(localeIdentifier: locale.identifier)
        case .unsupported: return .unsupportedLanguage
        @unknown default: return .unavailable
        }
    }

    /// Explicit action only: system-managed assets may require network and disk.
    func install(localeIdentifier: String, mode: TranscriptionMode = .file)
        async throws
    {
        guard SpeechTranscriber.isAvailable else {
            throw TranscriptionError.unavailable
        }
        guard
            let locale = await SpeechTranscriber.supportedLocale(
                equivalentTo: Locale(identifier: localeIdentifier)
            )
        else {
            throw TranscriptionError.unsupportedLanguage
        }
        let preset: SpeechTranscriber.Preset =
            mode == .live
            ? .timeIndexedProgressiveTranscription
            : .timeIndexedTranscriptionWithAlternatives
        let transcriber = SpeechTranscriber(locale: locale, preset: preset)
        do {
            var requested = false
            for _ in 0..<8 {
                try Task.checkCancellation()
                if await AssetInventory.status(forModules: [transcriber])
                    == .installed
                {
                    return
                }
                if !requested,
                    let request =
                        try await AssetInventory.assetInstallationRequest(
                            supporting: [transcriber])
                {
                    requested = true
                    try await request.downloadAndInstall()
                }
                // The system may briefly return no request while updating status.
                try await Task.sleep(for: .milliseconds(500))
            }
        } catch is CancellationError { throw TranscriptionError.cancelled }
        throw TranscriptionError.assetsMissing
    }
}
