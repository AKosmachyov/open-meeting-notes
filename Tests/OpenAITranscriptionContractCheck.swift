import Foundation
@main struct OpenAITranscriptionContractCheck {
    static func main() throws {
        let config = ProviderConfiguration(id: UUID(), name: "Fixture", kind: .openAICompatible,
            baseURL: URL(string: "https://api.openai.com/v1")!, model: "gpt-transcribe", credentialID: UUID())
        let request = try OpenAITranscriptionContract.request(configuration: config, secret: "fake", wav: Data("RIFFfixture".utf8), languages: ["en", "ru"], boundary: "FixtureBoundary")
        precondition(request.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions" && request.value(forHTTPHeaderField: "Authorization") == "Bearer fake")
        let body = String(data: request.httpBody!, encoding: .utf8)!
        precondition(body.contains("name=\"model\"\r\n\r\ngpt-transcribe") && body.contains("name=\"languages[]\"\r\n\r\nen") && body.contains("filename=\"audio.wav\"") && !body.contains("timestamp_granularities"))
        let locales = try OpenAITranscriptionContract.languageCodes(["zh-HK", "zh-TW", "en-US", "yue", "cmn"])
        precondition(locales == ["cmn", "en", "yue", "zh-hk", "zh-tw"])
        let localeRequest = try OpenAITranscriptionContract.request(configuration: config, secret: "fake", wav: Data("RIFFfixture".utf8), languages: locales, boundary: "FixtureBoundary")
        precondition(String(data: localeRequest.httpBody!, encoding: .utf8)!.contains("name=\"languages[]\"\r\n\r\nzh-hk"))
        let text = try OpenAITranscriptionContract.response(.init(status: 200, data: Data("{\"text\":\"hello\",\"languages\":[{\"code\":\"en\"}]}".utf8)))
        precondition(text == "hello")
        do { _ = try OpenAITranscriptionContract.response(.init(status: 429, data: Data())); fatalError("rate limit ignored") } catch TranscriptionError.unavailable {}
        var bad = config; bad.baseURL = URL(string: "https://elsewhere.test/v1")!
        do { _ = try OpenAITranscriptionContract.endpoint(bad); fatalError("unverified destination accepted") } catch TranscriptionError.unavailable {}
        print("Remote transcription request and response contract checks passed")
    }
}
