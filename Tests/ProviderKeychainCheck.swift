import Foundation

// Run in a logged-in macOS session. This check uses a disposable Keychain item.
@main struct ProviderKeychainCheck {
    static func main() async throws {
        let id = UUID()
        let store = KeychainProviderSecrets()
        do {
            try await store.put(id: id, secret: "fixture-provider-key")
            let stored = try await KeychainProviderSecrets().get(id: id)
            try require(stored == "fixture-provider-key", "Saved key could not be read")

            try await store.put(id: id, secret: "replacement-fixture-key")
            let replaced = try await store.get(id: id)
            try require(replaced == "replacement-fixture-key", "Updated key could not be read")

            try await store.remove(id: id)
            try await store.remove(id: id)
            let removed = try await store.get(id: id)
            try require(removed == nil, "Deleted key was still present")
        } catch {
            try? await store.remove(id: id)
            throw error
        }
        print("Provider Keychain checks passed.")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CheckFailure(message: message) }
    }

    private struct CheckFailure: Error {
        let message: String
    }
}
