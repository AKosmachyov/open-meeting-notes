import Foundation

nonisolated enum ProviderConnectionStatus: Equatable, Sendable { case reachable, unauthorized, rateLimited, unavailable, invalidResponse }
protocol ProviderConnectionTesting: Sendable {
    func test(configuration: ProviderConfiguration, secret: String?) async throws -> ProviderConnectionStatus
}
