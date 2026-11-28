import Foundation

nonisolated enum OpenAITranscriptionContract {
    static let model = "gpt-transcribe"
    static func languageCodes(_ hints: Set<String>) throws -> [String] {
        let mapped = try hints.map { value -> String in
            let normalized = value.lowercased().replacingOccurrences(of: "_", with: "-")
            if ["zh-cn", "zh-tw", "zh-hk"].contains(normalized) { return normalized }
            let primary = normalized.split(separator: "-").first.map(String.init) ?? ""
            guard (2...3).contains(primary.utf8.count), primary.utf8.allSatisfy({ (97...122).contains($0) }) else { throw TranscriptionError.unsupportedLanguage }
            return primary
        }
        return Array(Set(mapped)).sorted()
    }
    static func endpoint(_ configuration: ProviderConfiguration) throws -> URL {
        try ProviderEndpoint.validate(configuration)
        guard configuration.kind == .openAICompatible, configuration.model == model,
              configuration.baseURL.scheme?.lowercased() == "https", configuration.baseURL.host?.lowercased() == "api.openai.com",
              configuration.baseURL.port == nil || configuration.baseURL.port == 443,
              configuration.baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "v1" else { throw TranscriptionError.unavailable }
        return try ProviderEndpoint.url(configuration, path: "audio/transcriptions")
    }
    static func request(configuration: ProviderConfiguration, secret: String, wav: Data, languages: [String], boundary: String) throws -> URLRequest {
        let url = try endpoint(configuration)
        guard !secret.isEmpty, secret.utf8.count <= 8192, !secret.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !wav.isEmpty, wav.count <= 10_000_044, !boundary.isEmpty, boundary.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }),
              languages.count <= 10, languages.allSatisfy({ ((2...3).contains($0.utf8.count) && $0.utf8.allSatisfy { (97...122).contains($0) }) || ["zh-cn", "zh-tw", "zh-hk"].contains($0) }) else { throw TranscriptionError.invalidInput }
        var body = Data()
        func field(_ name: String, _ value: String) { body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)) }
        field("model", model)
        for language in languages { field("languages[]", language) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        guard body.count < 25_000_000 else { throw TranscriptionError.invalidInput }
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.timeoutInterval = 90
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
    static func response(_ response: ProviderHTTPResponse) throws -> String {
        switch response.status {
        case 200...299: break
        case 401, 403: throw TranscriptionError.permissionRequired
        case 413: throw TranscriptionError.invalidInput
        case 429: throw TranscriptionError.unavailable
        default: throw TranscriptionError.failed
        }
        guard response.data.count <= 2_000_000,
              let object = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any],
              let text = object["text"] as? String, text.utf8.count <= 1_000_000 else { throw TranscriptionError.invalidOutput }
        return text
    }
}
