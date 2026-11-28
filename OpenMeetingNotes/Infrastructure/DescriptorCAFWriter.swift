import AudioToolbox
import Darwin
import Foundation

nonisolated(unsafe) private let descriptorRead: AudioFile_ReadProc = { context, offset, requested, buffer, actual in
    let fd = context.load(as: Int32.self)
    var count: Int
    repeat { count = pread(fd, buffer, Int(requested), offset) } while count < 0 && errno == EINTR
    guard count >= 0 else { actual.pointee = 0; return OSStatus(errno) }
    actual.pointee = UInt32(count)
    return noErr
}
nonisolated(unsafe) private let descriptorWrite: AudioFile_WriteProc = { context, offset, requested, buffer, actual in
    let fd = context.load(as: Int32.self)
    var count: Int
    repeat { count = pwrite(fd, buffer, Int(requested), offset) } while count < 0 && errno == EINTR
    guard count >= 0 else { actual.pointee = 0; return OSStatus(errno) }
    actual.pointee = UInt32(count)
    return noErr
}
nonisolated(unsafe) private let descriptorSize: AudioFile_GetSizeProc = { context in
    var info = stat()
    return fstat(context.load(as: Int32.self), &info) == 0 ? info.st_size : -1
}
nonisolated(unsafe) private let descriptorResize: AudioFile_SetSizeProc = { context, size in
    ftruncate(context.load(as: Int32.self), size) == 0 ? noErr : OSStatus(errno)
}

/// A CAF file backed by a descriptor opened relative to no-follow directory
/// descriptors. File IO is only performed on the recording writer actor.
nonisolated final class DescriptorCAFWriter {
    enum FileError: Error { case unsafeDirectory, posix(Int32), audio(OSStatus), incompleteWrite }
    private let directoryFD: Int32
    private let fileFD: Int32
    private let context: UnsafeMutableRawPointer
    private var audioFile: AudioFileID?
    private let stagingName: String
    private let finalName: String
    private let bytesPerFrame: Int
    private var framePosition: Int64 = 0
    private var finalized = false

    init(root: URL, meetingID: UUID, sourceID: UUID, chunkID: UUID, sampleRate: Double, channels: UInt32) throws {
        guard sampleRate.isFinite, (8_000...192_000).contains(sampleRate), (1...8).contains(channels) else {
            throw FileError.incompleteWrite
        }
        let (ancestor, rootParts) = try Self.trustedAncestor(root)
        var directory = open(ancestor.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw FileError.posix(errno) }
        do {
            let parts = rootParts + ["audio", meetingID.uuidString, sourceID.uuidString]
            for part in parts {
                guard !part.isEmpty, part != ".", part != "..", !part.contains("/") else { throw FileError.unsafeDirectory }
                var next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0 && errno == ENOENT {
                    if mkdirat(directory, part, 0o700) != 0 && errno != EEXIST { throw FileError.posix(errno) }
                    next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else {
                    if errno == ELOOP || errno == ENOTDIR { throw FileError.unsafeDirectory }
                    throw FileError.posix(errno)
                }
                close(directory)
                directory = next
            }
            let staging = ".\(chunkID.uuidString).staging.caf"
            let final = "\(chunkID.uuidString).caf"
            let fd = openat(directory, staging, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw FileError.posix(errno) }
            let pointer = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<Int32>.size, alignment: MemoryLayout<Int32>.alignment)
            pointer.storeBytes(of: fd, as: Int32.self)
            var format = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: channels * 4,
                mFramesPerPacket: 1, mBytesPerFrame: channels * 4, mChannelsPerFrame: channels,
                mBitsPerChannel: 32, mReserved: 0)
            var file: AudioFileID?
            let status = AudioFileInitializeWithCallbacks(pointer, descriptorRead, descriptorWrite, descriptorSize,
                                                           descriptorResize, kAudioFileCAFType, &format,
                                                           AudioFileFlags(rawValue: 0), &file)
            guard status == noErr, let file else {
                if let file { _ = AudioFileClose(file) }
                close(fd); pointer.deallocate(); throw FileError.audio(status)
            }
            directoryFD = directory
            fileFD = fd
            context = pointer
            audioFile = file
            stagingName = staging
            finalName = final
            bytesPerFrame = Int(channels) * MemoryLayout<Float>.size
        } catch {
            close(directory)
            throw error
        }
    }

    /// Resolve an existing trusted ancestor (such as macOS /tmp), while leaving
    /// missing components for no-follow creation during descriptor traversal.
    private static func trustedAncestor(_ root: URL) throws -> (URL, [String]) {
        let normalized = root.standardizedFileURL
        guard normalized.path != "/", !normalized.lastPathComponent.isEmpty else { throw FileError.unsafeDirectory }
        // Never resolve the root itself: its final component must be opened
        // with O_NOFOLLOW even if it already exists or changes during setup.
        var ancestor = normalized.deletingLastPathComponent()
        var missing: [String] = [normalized.lastPathComponent]
        var info = stat()
        while lstat(ancestor.path, &info) != 0 {
            guard errno == ENOENT, ancestor.path != "/" else { throw FileError.posix(errno) }
            missing.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        guard let canonical = realpath(ancestor.path, nil) else { throw FileError.posix(errno) }
        defer { free(canonical) }
        let resolved = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        return (resolved, missing.reversed())
    }

    func write(_ data: Data, frames: Int) throws {
        guard let audioFile, !finalized, frames > 0, frames <= Int(UInt32.max),
              frames <= Int.max / bytesPerFrame, data.count == frames * bytesPerFrame,
              data.count <= Int(UInt32.max) else { throw FileError.incompleteWrite }
        var packets = UInt32(frames)
        let status = data.withUnsafeBytes { bytes in
            AudioFileWritePackets(audioFile, false, UInt32(bytes.count), nil, framePosition, &packets, bytes.baseAddress!)
        }
        guard status == noErr else { throw FileError.audio(status) }
        guard packets == frames else { throw FileError.incompleteWrite }
        framePosition += Int64(frames)
    }

    func finalize() throws {
        guard !finalized, let file = audioFile else { throw FileError.incompleteWrite }
        let status = AudioFileClose(file)
        audioFile = nil
        guard status == noErr else { throw FileError.audio(status) }
        guard fsync(fileFD) == 0 else { throw FileError.posix(errno) }
        var openInfo = stat(), pathInfo = stat()
        guard fstat(fileFD, &openInfo) == 0,
              fstatat(directoryFD, stagingName, &pathInfo, AT_SYMLINK_NOFOLLOW) == 0,
              openInfo.st_dev == pathInfo.st_dev, openInfo.st_ino == pathInfo.st_ino,
              (pathInfo.st_mode & S_IFMT) == S_IFREG else { throw FileError.unsafeDirectory }
        guard linkat(directoryFD, stagingName, directoryFD, finalName, 0) == 0 else { throw FileError.posix(errno) }
        guard fstatat(directoryFD, finalName, &pathInfo, AT_SYMLINK_NOFOLLOW) == 0,
              openInfo.st_dev == pathInfo.st_dev, openInfo.st_ino == pathInfo.st_ino,
              (pathInfo.st_mode & S_IFMT) == S_IFREG else {
            _ = unlinkat(directoryFD, finalName, 0)
            throw FileError.unsafeDirectory
        }
        guard unlinkat(directoryFD, stagingName, 0) == 0 else { throw FileError.posix(errno) }
        guard fsync(directoryFD) == 0 else { throw FileError.posix(errno) }
        finalized = true
    }

    deinit {
        if let audioFile { _ = AudioFileClose(audioFile) }
        close(fileFD)
        close(directoryFD)
        context.deallocate()
    }
}
