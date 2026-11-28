import Foundation

/// The composition root supplies the current default. Later model selection
/// can replace either adapter without coupling capture or views to a provider.
struct DefaultTranscriptionEngines: Sendable {
    let name: String
    let file: any FileTranscribing
    let live: any LiveTranscribing
}
