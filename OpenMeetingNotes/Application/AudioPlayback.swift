import Foundation

/// Presentation code owns this transport on the main actor; platform media
/// types and file access remain inside the concrete adapter.
@MainActor protocol AudioPlaybackTransport: AnyObject {
    var position: Double { get }
    var duration: Double { get }
    var unavailableChunkCount: Int { get }
    var isPlaying: Bool { get }
    var rate: Double { get }
    var volumeBoost: Double { get }
    func prepare(plan: PlaybackPlan) async throws
    func play() throws
    /// Plays only this interval at normal speed, then pauses. Replaces any playback.
    func preview(range: AudioRange) throws
    func pause()
    func seek(to position: Double) throws
    func setRate(_ rate: Double) throws
    func setVolumeBoost(_ value: Double) throws
    func stop()
}
extension AudioPlaybackTransport {
    var rate: Double { 1 }
    var volumeBoost: Double { 1 }
    func setVolumeBoost(_ value: Double) throws { if value != 1 { throw PlaybackRateError.unsupported } }
    func setRate(_ rate: Double) throws { if rate != 1 { throw PlaybackRateError.unsupported } }
}
enum PlaybackRateError: Error { case unsupported }
enum PlaybackPreparationError: Error { case tooManyOpenFiles }
