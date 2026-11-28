import Darwin
import Foundation

/// An independently serialized derived-artifact store. Its directory descriptor
/// is acquired while the meeting exists and is never recreated by a late task.
/// It does not use the recording metadata actor or touch audio chunk files.
actor LiveTranscriptSidecarStore: GenerationAwareLiveTranscriptStore {
    enum StoreError: Error, Equatable { case invalidInput, staleRevision, staleGeneration, notFound, unsafeStorage, corrupt, posix(Int32) }
    private let directory: Int32
    private let meetingID: UUID
    private let revisionID: UUID
    private let sourceIDs: Set<UUID>
    private let filename: String
    private let beforeCommit: @Sendable () throws -> Void
    private var record: LiveTranscriptRecord
    private var generations: [UUID: UInt64] = [:]

    init(root: URL, meetingID: UUID, revisionID: UUID, sourceIDs: Set<UUID>, create: Bool = true,
         beforeCommit: @escaping @Sendable () throws -> Void = {}) throws {
        guard !sourceIDs.isEmpty else { throw StoreError.invalidInput }
        var current = open(root.standardizedFileURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw StoreError.unsafeStorage }
        do {
            var rootInfo = stat()
            guard fstat(current, &rootInfo) == 0 else { throw StoreError.posix(errno) }
            for part in ["audio", meetingID.uuidString] {
                var next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0 && errno == ENOENT && create {
                    if mkdirat(current, part, 0o700) != 0 && errno != EEXIST { throw StoreError.posix(errno) }
                    next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                if next < 0 && errno == ENOENT && !create { throw StoreError.notFound }
                guard next >= 0 else { throw StoreError.unsafeStorage }
                var info = stat()
                guard fstat(next, &info) == 0, info.st_dev == rootInfo.st_dev else { close(next); throw StoreError.unsafeStorage }
                close(current); current = next
            }
            let filename = "live-\(revisionID.uuidString).json"
            let loaded = try Self.load(directory: current, name: filename, revisionID: revisionID, sources: sourceIDs)
            directory = current; self.meetingID = meetingID; self.revisionID = revisionID
            self.sourceIDs = sourceIDs; self.filename = filename; self.beforeCommit = beforeCommit
            record = loaded ?? LiveTranscriptRecord(sourceAudioRevisionID: revisionID, segments: [], gaps: [])
        } catch { close(current); throw error }
    }
    deinit { close(directory) }
    func snapshot() -> LiveTranscriptRecord { record }

    func appendLiveFinal(meetingID: UUID, revisionID: UUID, segment: TimedTranscriptSegment) throws {
        try validate(meetingID: meetingID, revisionID: revisionID)
        if let source = segment.sourceID, generations[source] != nil { throw StoreError.staleGeneration }
        try commitLiveFinal(segment)
    }
    private func commitLiveFinal(_ segment: TimedTranscriptSegment) throws {
        guard segment.isFinal, let source = segment.sourceID, sourceIDs.contains(source),
              !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Self.valid(segment.originalRange) else { throw StoreError.invalidInput }
        if let old = record.segments.first(where: { $0.id == segment.id }) {
            guard old == segment else { throw StoreError.invalidInput }; return
        }
        var next = record; next.segments.append(segment); try commit(next)
    }
    func setLiveGeneration(meetingID: UUID, revisionID: UUID, sourceID: UUID, generation: UInt64) throws {
        try validate(meetingID: meetingID, revisionID: revisionID)
        guard sourceIDs.contains(sourceID), generation > 0 else { throw StoreError.invalidInput }
        if let previous = generations[sourceID], generation < previous { throw StoreError.staleGeneration }
        generations[sourceID] = generation
    }
    func appendLiveFinal(meetingID: UUID, revisionID: UUID, segment: TimedTranscriptSegment, generation: UInt64) throws {
        try validate(meetingID: meetingID, revisionID: revisionID)
        guard let source = segment.sourceID, generations[source] == generation else { throw StoreError.staleGeneration }
        // Both the fence check and atomic commit execute within this actor turn.
        try commitLiveFinal(segment)
    }
    func appendLiveGap(meetingID: UUID, revisionID: UUID, gap: LiveTranscriptGap) throws {
        try validate(meetingID: meetingID, revisionID: revisionID)
        guard sourceIDs.contains(gap.sourceID), Self.valid(gap.range), gap.range.end > gap.range.start else { throw StoreError.invalidInput }
        if let old = record.gaps.first(where: { $0.id == gap.id }) {
            guard old == gap else { throw StoreError.invalidInput }; return
        }
        var next = record; next.gaps.append(gap); try commit(next)
    }
    private func validate(meetingID: UUID, revisionID: UUID) throws {
        guard self.meetingID == meetingID, self.revisionID == revisionID else { throw StoreError.staleRevision }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_nlink > 0 else { throw StoreError.unsafeStorage }
    }
    private func commit(_ next: LiveTranscriptRecord) throws {
        let data = try JSONEncoder().encode(next)
        guard data.count <= 64 * 1024 * 1024 else { throw StoreError.invalidInput }
        let staging = ".live-\(UUID().uuidString).staging"
        let fd = openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StoreError.posix(errno) }
        var renamed = false
        defer { close(fd); if !renamed { _ = unlinkat(directory, staging, 0) } }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw StoreError.posix(errno) }
                offset += n
            }
        }
        guard fsync(fd) == 0 else { throw StoreError.posix(errno) }
        try beforeCommit()
        guard renameat(directory, staging, directory, filename) == 0 else { throw StoreError.posix(errno) }
        renamed = true
        // Once rename succeeds, retain the new snapshot even if directory sync
        // fails; the file may already be visible and cannot be rolled back.
        record = next
        guard fsync(directory) == 0 else { throw StoreError.posix(errno) }
    }
    private nonisolated static func valid(_ range: AudioRange?) -> Bool {
        guard let range else { return true }
        return range.start.isFinite && range.end.isFinite && range.start >= 0 && range.end >= range.start
    }
    private nonisolated static func load(directory: Int32, name: String, revisionID: UUID, sources: Set<UUID>) throws -> LiveTranscriptRecord? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw StoreError.unsafeStorage }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= 64 * 1024 * 1024 else { throw StoreError.unsafeStorage }
        var data = Data(count: Int(info.st_size))
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw StoreError.corrupt }
                offset += n
            }
        }
        guard let result = try? JSONDecoder().decode(LiveTranscriptRecord.self, from: data), result.sourceAudioRevisionID == revisionID,
              Set(result.segments.map(\.id)).count == result.segments.count, Set(result.gaps.map(\.id)).count == result.gaps.count,
              result.segments.allSatisfy({ $0.isFinal && $0.sourceID.map(sources.contains) == true && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && valid($0.originalRange) }),
              result.gaps.allSatisfy({ sources.contains($0.sourceID) && valid($0.range) && $0.range.end > $0.range.start }) else { throw StoreError.corrupt }
        return result
    }
}
