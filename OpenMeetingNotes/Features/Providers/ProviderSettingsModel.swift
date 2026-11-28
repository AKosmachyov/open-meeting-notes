import Foundation
import Observation

@MainActor @Observable final class ProviderSettingsModel {
    private let store: any ProviderConfigurationStore
    private let secrets: any ProviderSecretStore
    private let tester: any ProviderConnectionTesting
    private let prepare: () async throws -> Void
    private(set) var configurations: [ProviderConfiguration] = []
    private(set) var selectedID: UUID?
    private(set) var busy = false
    private(set) var message: String?
    init(
        store: any ProviderConfigurationStore,
        secrets: any ProviderSecretStore,
        tester: any ProviderConnectionTesting,
        prepare: @escaping () async throws -> Void
    ) {
        self.store = store
        self.secrets = secrets
        self.tester = tester
        self.prepare = prepare
    }
    func refresh() async {
        do {
            try await prepare()
            try await store.recover()
            configurations = try await store.list()
            selectedID = try await store.selectedID()
            message = nil
        } catch {
            message =
                "Provider settings or Keychain cleanup could not be loaded."
        }
    }
    func save(_ configuration: ProviderConfiguration, secret: String?) async
        -> Bool
    {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            try await prepare()
            try await store.save(configuration, newSecret: secret)
            await refresh()
            return true
        } catch {
            message = Self.errorMessage(error)
            return false
        }
    }
    func select(_ id: UUID?) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await prepare()
            try await store.select(id: id)
            await refresh()
        } catch { message = "The provider selection could not be saved." }
    }
    func remove(_ id: UUID) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await prepare()
            try await store.remove(id: id)
            await refresh()
        } catch {
            await refresh()
            message =
                "Removal or Keychain cleanup failed. Try again after unlocking Keychain."
        }
    }
    struct ConnectionFeedback: Equatable, Sendable {
        let succeeded: Bool
        let message: String
    }

    func test(_ configuration: ProviderConfiguration) async {
        message = await testDraft(
            configuration,
            secret: nil,
            useSavedSecret: true
        ).message
    }

    /// Tests unsaved fields without persisting the draft or its credential.
    func testDraft(
        _ configuration: ProviderConfiguration,
        secret: String?,
        useSavedSecret: Bool
    ) async -> ConnectionFeedback {
        guard !busy else {
            return .init(
                succeeded: false,
                message:
                    "Another provider operation is in progress. Try again shortly."
            )
        }
        busy = true
        defer { busy = false }
        do {
            try ProviderEndpoint.validate(configuration)
            try await prepare()
            let credential: String?
            if let secret {
                credential = secret
            } else if useSavedSecret {
                credential = try await secrets.get(
                    id: configuration.credentialID
                )
            } else {
                credential = nil
            }
            switch try await tester.test(
                configuration: configuration,
                secret: credential
            ) {
            case .reachable:
                return .init(succeeded: true, message: "Connection successful")
            case .unauthorized:
                return .init(
                    succeeded: false,
                    message:
                        "The server rejected the API key. Check the key and try again."
                )
            case .rateLimited:
                return .init(
                    succeeded: false,
                    message:
                        "The server is rate limiting requests. Try again later."
                )
            case .unavailable:
                return .init(
                    succeeded: false,
                    message:
                        "Could not reach the model-list endpoint. Check the API base URL and that the server is running."
                )
            case .invalidResponse:
                return .init(
                    succeeded: false,
                    message:
                        "The server returned an unexpected model list. Check the provider type and API base URL."
                )
            }
        } catch {
            return .init(succeeded: false, message: Self.errorMessage(error))
        }
    }

    static func errorMessage(_ error: Error) -> String {
        switch error as? ProviderConfigurationError {
        case .invalidName: "Enter a provider name of 100 characters or fewer."
        case .invalidModel:
            "Enter a model ID of 300 bytes or fewer, without control characters."
        case .invalidURL:
            "Enter an HTTPS API base URL, or an HTTP loopback URL on this Mac. Remove credentials, query parameters and fragments."
        case .invalidCredential:
            "The API key is invalid. Remove line breaks and check its length."
        case .credentialUnavailable:
            "Could not access the API key. Unlock Keychain and try again."
        case .untrustedRedirect:
            "The server redirected the request. Enter its direct API base URL."
        case .network:
            "Could not connect to the server. Check the destination and your connection."
        case .storage, .notFound:
            "Could not save provider settings. Check storage access and try again."
        case nil:
            "The operation could not be completed. Check the destination, storage and Keychain access."
        }
    }
}
