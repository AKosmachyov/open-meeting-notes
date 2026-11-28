import Foundation

private actor DraftSecrets: ProviderSecretStore {
    private var reads = 0
    func put(id: UUID, secret: String) { }
    func get(id: UUID) -> String? { reads += 1; return "saved-key" }
    func remove(id: UUID) { }
    func readCount() -> Int { reads }
}

private actor DraftStore: ProviderConfigurationStore {
    private var saves = 0
    func recover() { }
    func list() -> [ProviderConfiguration] { [] }
    func selectedID() -> UUID? { nil }
    func save(_ configuration: ProviderConfiguration, newSecret: String?) { saves += 1 }
    func select(id: UUID?) { }
    func remove(id: UUID) { }
    func saveCount() -> Int { saves }
}

private actor DraftTester: ProviderConnectionTesting {
    private var keys: [String?] = []
    private var status: ProviderConnectionStatus = .reachable
    func test(configuration: ProviderConfiguration, secret: String?) -> ProviderConnectionStatus {
        keys.append(secret)
        return status
    }
    func setStatus(_ value: ProviderConnectionStatus) { status = value }
    func receivedKeys() -> [String?] { keys }
}

@main struct ProviderSettingsModelCheck {
    @MainActor static func main() async {
        let store = DraftStore(), secrets = DraftSecrets(), tester = DraftTester()
        let model = ProviderSettingsModel(store: store, secrets: secrets, tester: tester, prepare: {})
        let draft = ProviderConfiguration(id: UUID(), name: "Local notes", kind: .openAICompatible,
            baseURL: URL(string: "http://127.0.0.1:1234/v1")!, model: "fixture", credentialID: UUID())
        let keyless = await model.testDraft(draft, secret: nil, useSavedSecret: false)
        precondition(keyless.succeeded && !model.busy)
        let keylessReads = await secrets.readCount()
        precondition(keylessReads == 0, "New local drafts must not read Keychain")
        _ = await model.testDraft(draft, secret: "draft-key", useSavedSecret: true)
        _ = await model.testDraft(draft, secret: nil, useSavedSecret: true)
        let keys = await tester.receivedKeys()
        precondition(keys == [nil, "draft-key", "saved-key"], "Tests must use the draft key or retain an existing saved key")
        let saves = await store.saveCount()
        precondition(saves == 0, "Testing must not save a configuration")
        for status in [ProviderConnectionStatus.unauthorized, .rateLimited, .unavailable, .invalidResponse] {
            await tester.setStatus(status)
            let feedback = await model.testDraft(draft, secret: nil, useSavedSecret: false)
            precondition(!feedback.succeeded && !feedback.message.isEmpty && !model.busy)
        }
        var invalid = draft
        invalid.baseURL = URL(string: "http://example.com/v1")!
        let before = await tester.receivedKeys().count
        let rejected = await model.testDraft(invalid, secret: "sensitive-key", useSavedSecret: false)
        let after = await tester.receivedKeys().count
        precondition(!rejected.succeeded && before == after && !rejected.message.contains("sensitive-key"))
        invalid = draft
        invalid.name = ""
        let invalidName = await model.testDraft(invalid, secret: nil, useSavedSecret: false)
        precondition(!invalidName.succeeded && invalidName.message.contains("name"))
        print("Provider draft credential selection, feedback, validation and non-persistence checks passed")
    }
}
