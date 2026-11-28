import Foundation
actor FakeSecrets: ProviderSecretStore {
    var values: [UUID: String] = [:]
    var failPut = false, failRemove = false
    func put(id: UUID, secret: String) throws { if failPut { throw ProviderConfigurationError.credentialUnavailable }; values[id] = secret }
    func get(id: UUID) -> String? { values[id] }
    func remove(id: UUID) throws { if failRemove { throw ProviderConfigurationError.credentialUnavailable }; values.removeValue(forKey: id) }
    func setPutFailure(_ value: Bool) { failPut = value }
    func setRemoveFailure(_ value: Bool) { failRemove = value }
}
@main struct ProviderConfigurationCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omn-provider-check-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = FakeSecrets(), store = LocalProviderConfigurationStore(root: root, secrets: secrets)
        let config = ProviderConfiguration(id: UUID(), name: "Local", kind: .openAICompatible, baseURL: URL(string: "http://127.0.0.1:8000/v1")!, model: "fixture", credentialID: UUID())
        try ProviderEndpoint.validate(config)
        let endpoint = try ProviderEndpoint.url(config, path: "chat/completions"); precondition(endpoint.absoluteString == "http://127.0.0.1:8000/v1/chat/completions")
        var local = config; local.baseURL = URL(string: "http://localhost:8000/v1")!
        let localEndpoint = try ProviderEndpoint.url(local, path: "models"); precondition(localEndpoint.host == "127.0.0.1")
        var ipv6 = config; ipv6.baseURL = URL(string: "http://[::1]:8000/v1")!; try ProviderEndpoint.validate(ipv6)
        for raw in ["http://example.com/v1", "https://user:pass@example.com/v1", "https://example.com/v1?secret=x", "https://example.com/v1#x", "https://example.com/a%2Fb"] {
            var bad = config; bad.baseURL = URL(string: raw)!
            do { try ProviderEndpoint.validate(bad); fatalError("unsafe endpoint accepted") } catch ProviderConfigurationError.invalidURL {}
        }
        // A local provider can be saved and edited without touching Keychain.
        await secrets.setPutFailure(true)
        await secrets.setRemoveFailure(true)
        try await store.save(config, newSecret: nil)
        let keyless = try await store.list().first!
        let missingSecret = await secrets.get(id: keyless.credentialID)
        precondition(missingSecret == nil)
        var edited = keyless; edited.model = "local-model"
        try await store.save(edited, newSecret: nil)
        let keylessReloaded = try await store.list().first!
        precondition(keylessReloaded.model == "local-model" && keylessReloaded.credentialID == keyless.credentialID)
        await secrets.setPutFailure(false)
        await secrets.setRemoveFailure(false)
        try await store.save(config, newSecret: "secret-one")
        let saved = try await store.list().first!, first = saved.credentialID
        let firstSecret = await secrets.get(id: first); precondition(firstSecret == "secret-one")
        try await store.select(id: saved.id)
        let metadata = try String(contentsOf: root.appendingPathComponent("providers.json"), encoding: .utf8)
        precondition(!metadata.contains("secret-one"))
        try await store.save(saved, newSecret: "secret-two")
        let updated = try await store.list().first!, second = updated.credentialID
        let oldSecret = await secrets.get(id: first), updatedSecret = await secrets.get(id: second)
        precondition(first != second && oldSecret == nil && updatedSecret == "secret-two")
        await secrets.setPutFailure(true)
        do { try await store.save(updated, newSecret: "secret-three"); fatalError("keychain failure ignored") } catch ProviderConfigurationError.credentialUnavailable {}
        await secrets.setPutFailure(false)
        let afterFailure = try await store.list().first!; precondition(afterFailure.credentialID == second)
        await secrets.setRemoveFailure(true)
        do { try await store.remove(id: updated.id); fatalError("cleanup failure ignored") } catch ProviderConfigurationError.credentialUnavailable {}
        let removed = try await store.list(), selection = try await store.selectedID()
        let pendingSecret = await secrets.get(id: second); precondition(removed.isEmpty && selection == nil && pendingSecret == "secret-two")
        await secrets.setRemoveFailure(false); try await store.recover()
        let clearedSecret = await secrets.get(id: second); precondition(clearedSecret == nil)
        print("Provider configuration, credential cleanup and redaction checks passed")
    }
}
