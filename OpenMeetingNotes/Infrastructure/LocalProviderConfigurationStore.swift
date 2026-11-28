import Darwin
import Foundation

/// Metadata contains opaque credential IDs only. A durable cleanup journal
/// ensures interrupted replacements and removals never silently retain keys.
actor LocalProviderConfigurationStore: ProviderConfigurationStore {
    private struct State: Codable {
        var version = 1
        var configurations: [ProviderConfiguration] = []
        var selected: UUID?
        var pendingCredentialDeletion: [UUID] = []
    }
    private let root: URL
    private let secrets: any ProviderSecretStore
    private var busy = false
    init(root: URL, secrets: any ProviderSecretStore) { self.root = root; self.secrets = secrets }
    func list() throws -> [ProviderConfiguration] { try read().configurations }
    func selectedID() throws -> UUID? { try read().selected }
    func save(_ value: ProviderConfiguration, newSecret: String?) async throws {
        guard !busy else { throw ProviderConfigurationError.storage }; busy = true; defer { busy = false }
        try ProviderEndpoint.validate(value)
        if let secret = newSecret {
            guard !secret.isEmpty, secret.utf8.count <= 8192, !secret.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw ProviderConfigurationError.invalidCredential }
        }
        var state = try read(); try await clean(&state)
        let old = state.configurations.first { $0.id == value.id }
        let credentialID = newSecret == nil ? (old?.credentialID ?? UUID()) : UUID()
        let config = ProviderConfiguration(id: value.id, name: value.name.trimmingCharacters(in: .whitespacesAndNewlines), kind: value.kind,
            baseURL: value.baseURL, model: value.model.trimmingCharacters(in: .whitespacesAndNewlines), credentialID: credentialID)
        guard !state.configurations.contains(where: { $0.id != config.id && $0.credentialID == credentialID }) else { throw ProviderConfigurationError.storage }
        if let secret = newSecret {
            state.pendingCredentialDeletion.append(credentialID); try write(state)
            do { try await secrets.put(id: credentialID, secret: secret) }
            catch { try? await clean(&state); throw error }
        }
        state.configurations.removeAll { $0.id == config.id }; state.configurations.append(config)
        state.configurations.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if let old, old.credentialID != credentialID { state.pendingCredentialDeletion.append(old.credentialID) }
        try write(state)
        try await clean(&state)
    }
    func select(id: UUID?) throws {
        guard !busy else { throw ProviderConfigurationError.storage }; busy = true; defer { busy = false }
        var state = try read()
        guard id == nil || state.configurations.contains(where: { $0.id == id }) else { throw ProviderConfigurationError.notFound }
        state.selected = id; try write(state)
    }
    func remove(id: UUID) async throws {
        guard !busy else { throw ProviderConfigurationError.storage }; busy = true; defer { busy = false }
        var state = try read(); try await clean(&state)
        guard let old = state.configurations.first(where: { $0.id == id }) else { throw ProviderConfigurationError.notFound }
        state.configurations.removeAll { $0.id == id }; if state.selected == id { state.selected = nil }
        state.pendingCredentialDeletion.append(old.credentialID); try write(state)
        try await clean(&state)
    }
    func recover() async throws {
        guard !busy else { throw ProviderConfigurationError.storage }; busy = true; defer { busy = false }
        var state = try read(); try await clean(&state)
    }
    private func clean(_ state: inout State) async throws {
        let referenced = Set(state.configurations.map(\.credentialID))
        for id in Set(state.pendingCredentialDeletion) where !referenced.contains(id) { try await secrets.remove(id: id) }
        if !state.pendingCredentialDeletion.isEmpty { state.pendingCredentialDeletion = []; try write(state) }
    }
    private func read() throws -> State {
        let dir = try directory(); defer { close(dir) }
        let fd = openat(dir, "providers.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return State() }
        guard fd >= 0 else { throw ProviderConfigurationError.storage }; defer { close(fd) }
        var statInfo = stat(); guard fstat(fd, &statInfo) == 0, (statInfo.st_mode & S_IFMT) == S_IFREG, (0...1_000_000).contains(statInfo.st_size) else { throw ProviderConfigurationError.storage }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true { let n = Darwin.read(fd, &buffer, buffer.count); guard n >= 0 else { throw ProviderConfigurationError.storage }; if n == 0 { break }; data.append(contentsOf: buffer[0..<n]); guard data.count <= 1_000_000 else { throw ProviderConfigurationError.storage } }
        guard let state = try? JSONDecoder().decode(State.self, from: data), state.version == 1,
              Set(state.configurations.map(\.id)).count == state.configurations.count,
              Set(state.configurations.map(\.credentialID)).count == state.configurations.count,
              state.selected.map({ id in state.configurations.contains { $0.id == id } }) ?? true else { throw ProviderConfigurationError.storage }
        for config in state.configurations { try ProviderEndpoint.validate(config) }
        return state
    }
    private func write(_ state: State) throws {
        let data = try JSONEncoder().encode(state); guard data.count <= 1_000_000 else { throw ProviderConfigurationError.storage }
        let dir = try directory(); defer { close(dir) }
        let name = ".providers-\(UUID().uuidString).tmp", fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProviderConfigurationError.storage }; defer { close(fd); _ = unlinkat(dir, name, 0) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count { let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset); guard n > 0 else { throw ProviderConfigurationError.storage }; offset += n }
        }
        guard fsync(fd) == 0, renameat(dir, name, dir, "providers.json") == 0, fsync(dir) == 0 else { throw ProviderConfigurationError.storage }
    }
    private func directory() throws -> Int32 {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw ProviderConfigurationError.storage }; return dir
    }
}
