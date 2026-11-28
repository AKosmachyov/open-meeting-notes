import Foundation

@main struct ModelCatalogCheck {
    static func main() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let decoder = JSONDecoder()
        let catalog = try decoder.decode(ModelCatalog.self, from: data)
        try catalog.validate(allowedDownloadHosts: ["huggingface.co"])
        precondition(catalog.models.count == 76)
        precondition(catalog.models.filter(\.isTranscriptionModel).count == 73)
        precondition(Set(catalog.models.compactMap(\.handyModelID)).count == 76)
        precondition(catalog.models.filter { $0.integration == .available }.count == 6)
        for id in ["gigaam-v3-e2e-ctc", "gigaam-v3-rnnt"] {
            guard let gigaam = catalog.models.first(where: { $0.id == id }) else { fatalError("Missing GigaAM model") }
            precondition(gigaam.integration == .available && gigaam.runtime == "transcribe.cpp-0.4.1")
            precondition(gigaam.modes == [.file] && gigaam.languages == ["ru"] && gigaam.offlineAfterInstall == true)
        }
        let russian = catalog.models.first { $0.id == "gigaam-v3-rnnt-q8" }!
        let english = catalog.models.first { $0.id == "parakeet-unified-en-0.6b" }!
        precondition(LocalModelDescriptor.sortedByLanguageSupport([english, russian], preferredLanguages: ["ru_RU"]).first?.id == russian.id)
        precondition(LocalModelDescriptor.sortedByLanguageSupport([russian, english], preferredLanguages: ["en-US"]).first?.id == english.id)
        let broadest = LocalModelDescriptor.sortedByLanguageSupport(catalog.models.filter(\.isTranscriptionModel), preferredLanguages: [])
        precondition(zip(broadest, broadest.dropFirst()).allSatisfy { $0.supportedLanguageCodes.count >= $1.supportedLanguageCodes.count })
        let utility = catalog.models.first { $0.catalogRole == "vad" }!
        precondition(utility.supportedLanguageCodes.isEmpty && !utility.isTranscriptionModel)
        for id in ["whisper-small", "whisper-large-v3-turbo"] {
            guard let whisper = catalog.models.first(where: { $0.id == id }) else { fatalError("Missing Whisper model") }
            precondition(whisper.integration == .available && whisper.modes == [.file] && whisper.languages.contains("es"))
        }
        guard let multilingual = catalog.models.first(where: { $0.id == "nemotron-3.5-asr-q8" }) else { fatalError("Missing model") }
        precondition(multilingual.modes.contains(.live) && multilingual.modes.contains(.file) && multilingual.languages.contains("ru-RU") && multilingual.quality.kind == .unknown)
        precondition(multilingual.integration == .available && multilingual.offlineAfterInstall == true)
        precondition(multilingual.supportsLanguage("fr_CA") && multilingual.supportsLanguage("uk-UA"))
        precondition(multilingual.supportedLanguageCodes.count < multilingual.languages.count)
        precondition(multilingual.handyBenchmark?.grade("en") == "B" && multilingual.handyBenchmark?.grade("ru") == "C")
        precondition(multilingual.handyBenchmark?.speedLevel == 4)
        let benchmark = HandyModelBenchmark(errors: ["a": 4.83, "b": 5.35, "c": 10.3, "d": 20, "f": 30], rtf: 10)
        precondition(benchmark.grade("a") == "A−" && benchmark.grade("b") == "B+" && benchmark.grade("c") == "C+")
        precondition(benchmark.grade("d") == "D" && benchmark.grade("f") == "F" && benchmark.grade("missing") == nil && benchmark.speedLevel == 3)
        guard let speaker = catalog.diarizationModels?.first else { fatalError("Missing speaker model") }
        precondition(speaker.components.count == 10 && speaker.components.allSatisfy { $0.artifact.sizeBytes > 0 })
        precondition(speaker.metadata?.languages.kind == .unknown && speaker.metadata?.hardware.kind == .measured && speaker.metadata?.speed.kind == .measured && speaker.metadata?.quality.kind == .measured)
        guard let identity = catalog.speakerIdentityModels?.first else { fatalError("Missing identity model") }
        precondition(identity.metadata?.languages.kind == .unknown && identity.metadata?.quality.kind == .measured)
        var missingEvidence = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var metadataGroups = missingEvidence["speakerIdentityModels"] as! [[String: Any]]
        var metadata = metadataGroups[0]["metadata"] as! [String: Any]
        var quality = metadata["quality"] as! [String: Any]
        quality["reference"] = NSNull()
        metadata["quality"] = quality; metadataGroups[0]["metadata"] = metadata; missingEvidence["speakerIdentityModels"] = metadataGroups
        let ungrounded = try decoder.decode(ModelCatalog.self, from: JSONSerialization.data(withJSONObject: missingEvidence))
        do { try ungrounded.validate(allowedDownloadHosts: ["huggingface.co"]); fatalError("ungrounded speaker evidence accepted") } catch CatalogError.invalidModel {}
        var legacy = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var legacyGroups = legacy["speakerIdentityModels"] as! [[String: Any]]
        legacyGroups[0].removeValue(forKey: "metadata"); legacy["speakerIdentityModels"] = legacyGroups
        let oldCatalog = try decoder.decode(ModelCatalog.self, from: JSONSerialization.data(withJSONObject: legacy))
        try oldCatalog.validate(allowedDownloadHosts: ["huggingface.co"])
        precondition(oldCatalog.speakerIdentityModels?.first?.metadata == nil)
        var unsafeObject = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var groups = unsafeObject["diarizationModels"] as! [[String: Any]]
        var parts = groups[0]["components"] as! [[String: Any]]
        parts[0]["relativePath"] = "../config.json"
        groups[0]["components"] = parts
        unsafeObject["diarizationModels"] = groups
        let unsafePath = try decoder.decode(ModelCatalog.self, from: JSONSerialization.data(withJSONObject: unsafeObject))
        do { try unsafePath.validate(allowedDownloadHosts: ["huggingface.co"]); fatalError("unsafe path accepted") } catch CatalogError.invalidArtifact {}
        var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var models = object["models"] as! [[String: Any]]
        var artifact = models[0]["artifact"] as! [String: Any]
        artifact["sha256"] = "bad"
        models[0]["artifact"] = artifact
        object["models"] = models
        let badDigest = try decoder.decode(ModelCatalog.self, from: JSONSerialization.data(withJSONObject: object))
        do { try badDigest.validate(allowedDownloadHosts: ["huggingface.co"]); fatalError("bad digest accepted") } catch CatalogError.invalidArtifact {}
        artifact["sha256"] = String(repeating: "a", count: 64)
        artifact["downloadURL"] = "https://untrusted.example/model"
        models[0]["artifact"] = artifact
        object["models"] = models
        let badHost = try decoder.decode(ModelCatalog.self, from: JSONSerialization.data(withJSONObject: object))
        do { try badHost.validate(allowedDownloadHosts: ["huggingface.co"]); fatalError("untrusted host accepted") } catch CatalogError.untrustedURL {}
        print("Model catalog checks passed")
    }
}
