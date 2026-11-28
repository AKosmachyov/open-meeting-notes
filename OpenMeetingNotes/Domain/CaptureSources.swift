import Foundation

enum CaptureAuthorization: Equatable, Sendable {
    case authorized, notDetermined, denied, restricted
}

/// Hide system identifiers and transient aggregate devices that do not give
/// people a useful source name. Named virtual microphones remain selectable.
nonisolated func isReadableCaptureSourceName(_ name: String) -> Bool {
    let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return !normalized.isEmpty && !normalized.hasPrefix("com.") &&
        !normalized.hasPrefix("process ") && !normalized.hasPrefix("cadefaultdeviceaggregate-") &&
        normalized != "openmeetingnotes recording"
}

struct MicrophoneSource: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    var isSystemDefault: Bool = false
}

/// System components can publish audio without being useful application choices.
/// Keep ordinary apps, including Apple's apps in /System/Applications, selectable.
nonisolated func isSystemAudioService(bundleURL: URL) -> Bool {
    let path = bundleURL.standardizedFileURL.path
    return path.hasPrefix("/System/Library/") || path.hasPrefix("/usr/libexec/")
}

/// A bundle and its currently discovered Core Audio process objects.
struct ApplicationAudioSource: Identifiable, Hashable, Sendable {
    let id: String
    let processObjectIDs: [UInt32]
    let processIDs: [Int32]
    let isOutputActive: Bool
    var displayName: String? = nil

    func matchesSearch(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || id.localizedCaseInsensitiveContains(term)
            || (displayName?.localizedCaseInsensitiveContains(term) ?? false)
            || processIDs.contains { String($0).contains(term) }
    }
}

struct AudioProcess: Sendable {
    let objectID: UInt32
    let processID: Int32
    let bundleIdentifier: String
    let isOutputActive: Bool
}

/// Core Audio helper bundle identifiers follow the same grouping rule for
/// discovery and for detecting when a recording selection has changed.
nonisolated func audioProcessGroupID(_ bundleIdentifier: String) -> String {
    let parts = bundleIdentifier.components(separatedBy: ".")
    let helperIndex = parts.firstIndex { $0.lowercased() == "helper" }
    return helperIndex.map { parts.prefix($0).joined(separator: ".") } ?? bundleIdentifier
}

/// Bundleless processes are identified by PID in both discovery and the
/// selection watcher. Unreadable identity is handled separately by callers.
nonisolated func audioProcessGroupID(bundleIdentifier: String?, pid: UInt32) -> String? {
    if let bundleIdentifier, !bundleIdentifier.isEmpty { return audioProcessGroupID(bundleIdentifier) }
    guard pid > 0, Int32(bitPattern: pid) > 0 else { return nil }
    return "process:\(pid)"
}

/// Group exact helper bundle suffixes only; unrelated services stay separate.
func groupAudioProcesses(_ processes: [AudioProcess]) -> [ApplicationAudioSource] {
    var groups: [String: [AudioProcess]] = [:]
    for process in processes {
        let name = audioProcessGroupID(process.bundleIdentifier)
        guard !name.isEmpty else { continue }
        groups[name, default: []].append(process)
    }
    return groups.map { name, members in
        ApplicationAudioSource(id: name, processObjectIDs: members.map(\.objectID).sorted(),
                               processIDs: members.map(\.processID).sorted(),
                               isOutputActive: members.contains(where: \.isOutputActive))
    }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
}

@MainActor protocol CaptureSourceDiscovery {
    func microphoneAuthorization() -> CaptureAuthorization
    func requestMicrophoneAuthorization() async -> CaptureAuthorization
    func microphones() throws -> [MicrophoneSource]
    func applications() throws -> [ApplicationAudioSource]
}

/// Monitoring is optional and does not persist or transmit samples.
@MainActor protocol MicrophoneActivityMonitoring {
    func start(deviceID: String, onLevel: @escaping @Sendable (Float) -> Void) async throws
    func stop() async throws
}

@MainActor protocol ProcessAudioActivityMonitoring {
    func start(processObjectIDs: [UInt32], onLevel: @escaping @Sendable (Float) -> Void) async throws
    func stop() async throws
}
