import Foundation

nonisolated enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case claude, openAICompatible

    var defaultBaseURL: URL {
        switch self {
        case .claude: URL(string: "https://api.anthropic.com/v1")!
        case .openAICompatible: URL(string: "https://api.openai.com/v1")!
        }
    }

    var defaultModel: String {
        switch self {
        case .claude: "claude-haiku-5-5"
        case .openAICompatible: "gpt-6-luna"
        }
    }
}
nonisolated struct ProviderConfiguration: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var kind: ProviderKind
    /// API prefix, or a server root (OpenAI-compatible roots default to /v1).
    var baseURL: URL
    var model: String
    let credentialID: UUID
}
nonisolated enum ProviderConfigurationError: Error, Equatable { case invalidName, invalidModel, invalidURL, invalidCredential, notFound, storage, credentialUnavailable, network, untrustedRedirect }
nonisolated enum ProviderEndpoint {
    static func validate(_ config: ProviderConfiguration) throws {
        guard !config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, config.name.count <= 100 else { throw ProviderConfigurationError.invalidName }
        guard !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, config.model.utf8.count <= 300,
              !config.model.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw ProviderConfigurationError.invalidModel }
        guard let parts = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              !parts.percentEncodedPath.contains("%"), !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !parts.path.contains("\\"), !parts.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)) else { throw ProviderConfigurationError.invalidURL }
    }
    static func url(_ config: ProviderConfiguration, path: String) throws -> URL {
        try validate(config)
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        } }) else { throw ProviderConfigurationError.invalidURL }
        var base = config.baseURL
        // LM Studio displays a server origin. Use the standard API prefix when
        // no path was supplied, while preserving explicit/custom prefixes.
        if config.kind == .openAICompatible, base.path.isEmpty || base.path == "/" {
            base.appendPathComponent("v1", isDirectory: false)
        }
        if var components = URLComponents(url: base, resolvingAgainstBaseURL: false), components.scheme?.lowercased() == "http", components.host?.lowercased() == "localhost" {
            components.host = "127.0.0.1"
            guard let rewritten = components.url else { throw ProviderConfigurationError.invalidURL }
            base = rewritten
        }
        return parts.reduce(base) { $0.appendingPathComponent(String($1), isDirectory: false) }
    }
}
protocol ProviderSecretStore: Sendable {
    func put(id: UUID, secret: String) async throws
    func get(id: UUID) async throws -> String?
    func remove(id: UUID) async throws
}
protocol ProviderConfigurationStore: Sendable {
    func recover() async throws
    func list() async throws -> [ProviderConfiguration]
    func selectedID() async throws -> UUID?
    func save(_ configuration: ProviderConfiguration, newSecret: String?) async throws
    func select(id: UUID?) async throws
    func remove(id: UUID) async throws
}
