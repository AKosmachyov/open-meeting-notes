import Darwin
import Foundation

/// Local, private embeddings; callers hold the shared application-store lease.
/// No audio, vectors, or derived identity data are written to diagnostics.
actor LocalSpeakerEnrollmentStore: SpeakerEnrollmentStore {
    private let root: URL
    init(root: URL) { self.root = root.standardizedFileURL }
    func enroll(_ item: SpeakerEnrollment) throws {
        try SpeakerIdentityMatching.validate(item.vector, space: item.space)
        guard item.originalRange.start.isFinite, item.originalRange.end.isFinite,
              item.originalRange.start >= 0, item.originalRange.end > item.originalRange.start else { throw SpeakerIdentityError.invalidEnrollment }
        let dir = try openDirectory(); defer { close(dir) }
        var items = try read(dir)
        guard !items.contains(where: { $0.id == item.id }) else { throw SpeakerIdentityError.invalidEnrollment }
        // Re-enrolling this exact label replaces its previous attribution; it
        // must not leave a stale sample attached to another participant.
        items.removeAll { $0.seriesID == item.seriesID && $0.meetingID == item.meetingID && $0.diarizationRevisionID == item.diarizationRevisionID && $0.speakerID == item.speakerID }
        guard items.filter({ $0.seriesID == item.seriesID && $0.participantID == item.participantID }).count < 50 else { throw SpeakerIdentityError.invalidEnrollment }
        items.append(item); try write(items, dir: dir)
    }
    func enrollments(seriesID: UUID) throws -> [SpeakerEnrollment] {
        let dir = try openDirectory(); defer { close(dir) }
        return try read(dir).filter { $0.seriesID == seriesID }
    }
    func removeEnrollment(id: UUID) throws {
        let dir = try openDirectory(); defer { close(dir) }
        var items = try read(dir); items.removeAll { $0.id == id }; try write(items, dir: dir)
    }
    func removeParticipant(seriesID: UUID, participantID: UUID) throws {
        let dir = try openDirectory(); defer { close(dir) }
        var items = try read(dir); items.removeAll { $0.seriesID == seriesID && $0.participantID == participantID }; try write(items, dir: dir)
    }
    func removeSeries(id: UUID) throws {
        let dir = try openDirectory(); defer { close(dir) }
        var items = try read(dir); items.removeAll { $0.seriesID == id }; try write(items, dir: dir)
    }
    func removeMeeting(id: UUID) throws {
        let dir = try openDirectory(); defer { close(dir) }
        var items = try read(dir); items.removeAll { $0.meetingID == id }; try write(items, dir: dir)
    }
    private func openDirectory() throws -> Int32 {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let base = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { throw SpeakerIdentityError.storage }; defer { close(base) }
        if mkdirat(base, "speaker-profiles", 0o700) != 0 && errno != EEXIST { throw SpeakerIdentityError.storage }
        let dir = openat(base, "speaker-profiles", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw SpeakerIdentityError.storage }
        return dir
    }
    private func read(_ dir: Int32) throws -> [SpeakerEnrollment] {
        let fd = openat(dir, "enrollments.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return [] }
        guard fd >= 0 else { throw SpeakerIdentityError.storage }; defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0, info.st_size <= 10_000_000 else { throw SpeakerIdentityError.storage }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 { throw SpeakerIdentityError.storage }; if count == 0 { break }
            data.append(contentsOf: buffer[0..<count]); guard data.count <= 10_000_000 else { throw SpeakerIdentityError.storage }
        }
        guard let items = try? JSONDecoder().decode([SpeakerEnrollment].self, from: data), Set(items.map(\.id)).count == items.count else { throw SpeakerIdentityError.storage }
        for item in items {
            try SpeakerIdentityMatching.validate(item.vector, space: item.space)
            guard item.originalRange.start.isFinite, item.originalRange.end.isFinite, item.originalRange.start >= 0, item.originalRange.end > item.originalRange.start else { throw SpeakerIdentityError.storage }
        }
        return items
    }
    private func write(_ items: [SpeakerEnrollment], dir: Int32) throws {
        let data = try JSONEncoder().encode(items)
        guard data.count <= 10_000_000 else { throw SpeakerIdentityError.storage }
        let name = ".\(UUID().uuidString).tmp"
        let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SpeakerIdentityError.storage }
        defer { close(fd); _ = unlinkat(dir, name, 0) }
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard count > 0 else { throw SpeakerIdentityError.storage }; offset += count
            }
        }
        guard fsync(fd) == 0, renameat(dir, name, dir, "enrollments.json") == 0, fsync(dir) == 0 else { throw SpeakerIdentityError.storage }
    }
}
