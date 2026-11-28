import Foundation
nonisolated enum AudioImportError: Error, Equatable { case unsupported, tooLarge, tooLong, invalidAudio, storage, cancelled, cleanupRequired }
