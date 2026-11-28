import Foundation
@main struct ProviderConnectionCheck {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else { fatalError("port and marker directory") }
        let root = "http://127.0.0.1:\(CommandLine.arguments[1])"
        let config = ProviderConfiguration(id: UUID(), name: "fixture", kind: .openAICompatible,
            baseURL: URL(string: root + "/v1")!, model: "fixture", credentialID: UUID())
        let tester = URLSessionProviderConnectionTester()
        let ok = try await tester.test(configuration: config, secret: "fixture-key")
        let denied = try await tester.test(configuration: config, secret: "wrong")
        precondition(ok == .reachable && denied == .unauthorized)
        // A server origin, as shown in LM Studio, uses the /v1 model endpoint.
        for suffix in ["", "/"] {
            var origin = config; origin.baseURL = URL(string: root + suffix)!
            let status = try await tester.test(configuration: origin, secret: "fixture-key")
            precondition(status == .reachable)
            let completion = try ProviderEndpoint.url(origin, path: "chat/completions")
            precondition(completion.absoluteString == root + "/v1/chat/completions")
        }
        var custom = config; custom.baseURL = URL(string: root + "/custom/api")!
        let customEndpoint = try ProviderEndpoint.url(custom, path: "chat/completions")
        precondition(customEndpoint.absoluteString == root + "/custom/api/chat/completions")
        var redirect = config; redirect.baseURL = URL(string: root + "/redirect")!
        do { _ = try await tester.test(configuration: redirect, secret: "fixture-key"); fatalError("redirect followed") }
        catch ProviderConfigurationError.untrustedRedirect {}
        precondition(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("get-followed").path))
        print("Provider connection and redirect checks passed")
    }
}
