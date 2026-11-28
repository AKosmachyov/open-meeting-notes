import Foundation

/// Values are supplied by a versioned catalog; estimates remain explicitly
/// distinguished from measurements and unknown values.
nonisolated struct ModelCatalog: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let models: [LocalModelDescriptor]
    var diarizationModels: [DiarizationModelDescriptor]? = nil
    var speakerIdentityModels: [DiarizationModelDescriptor]? = nil

    func validate(allowedDownloadHosts: Set<String>) throws {
        guard schemaVersion == 1, !models.isEmpty,
              Set(models.map(\.id)).count == models.count else { throw CatalogError.invalidCatalog }
        for model in models { try model.validate(allowedDownloadHosts: allowedDownloadHosts) }
        let groups = (diarizationModels ?? []) + (speakerIdentityModels ?? [])
        let componentIDs = groups.flatMap { group in group.components.map { group.componentDescriptor($0).id } }
        guard Set(groups.map(\.id)).count == groups.count,
              Set(componentIDs).count == componentIDs.count,
              Set(groups.map(\.id) + componentIDs).count == groups.count + componentIDs.count,
              Set(groups.map(\.id) + componentIDs).isDisjoint(with: Set(models.map(\.id))) else { throw CatalogError.invalidCatalog }
        for group in groups { try group.validate(allowedDownloadHosts: allowedDownloadHosts) }
    }
}

/// Each compiled-model component is independently verified by the ordinary
/// content-addressed asset store. A group is usable only when all are present.
nonisolated struct DiarizationModelDescriptor: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let version: String
    let runtime: String
    let license: ModelLicense
    let components: [DiarizationModelComponent]
    var metadata: SpeakerModelMetadata? = nil

    func componentDescriptor(_ component: DiarizationModelComponent) -> LocalModelDescriptor {
        let evidence = ModelEvidence(kind: .unknown, description: "See the speaker model evaluation.", sourceURL: nil, reference: nil)
        return LocalModelDescriptor(id: "\(id)-\(component.id)", name: name, version: version, runtime: runtime,
            integration: .available, artifact: component.artifact, license: license, languages: ["und"], modes: [.file],
            offlineAfterInstall: true, timing: "Speaker turns", hardware: evidence, speed: evidence, quality: evidence)
    }
    func validate(allowedDownloadHosts: Set<String>) throws {
        guard !components.isEmpty, Set(components.map(\.id)).count == components.count,
              Set(components.map(\.relativePath)).count == components.count else { throw CatalogError.invalidCatalog }
        for component in components {
            let parts = component.relativePath.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46
            } }),
                  parts.last.map(String.init) == component.artifact.fileName else { throw CatalogError.invalidArtifact }
            try componentDescriptor(component).validate(allowedDownloadHosts: allowedDownloadHosts)
        }
        if let metadata {
            for evidence in [metadata.languages, metadata.hardware, metadata.speed, metadata.quality] {
                guard !evidence.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      evidence.kind == .unknown || evidence.sourceURL != nil || !(evidence.reference ?? "").isEmpty else { throw CatalogError.invalidModel }
                if let source = evidence.sourceURL, source.scheme?.lowercased() != "https" { throw CatalogError.untrustedURL }
            }
        }
    }
}
nonisolated struct SpeakerModelMetadata: Codable, Equatable, Sendable {
    let languages: ModelEvidence
    let hardware: ModelEvidence
    let speed: ModelEvidence
    let quality: ModelEvidence
}
nonisolated struct DiarizationModelComponent: Codable, Equatable, Sendable {
    let id: String
    let relativePath: String
    let artifact: ModelArtifact
}

nonisolated enum CatalogError: Error, Equatable { case invalidCatalog, invalidModel, invalidArtifact, untrustedURL }
nonisolated enum ModelEvidenceKind: String, Codable, Sendable { case measured, publisherEstimate, unknown }
nonisolated enum ModelIntegrationStatus: String, Codable, Sendable { case candidate, available }
nonisolated struct ModelEvidence: Codable, Equatable, Sendable {
    let kind: ModelEvidenceKind
    let description: String
    let sourceURL: URL?
    let reference: String?
}
nonisolated struct ModelArtifact: Codable, Equatable, Sendable {
    let fileName: String
    let downloadURL: URL
    let sizeBytes: Int64
    let sha256: String
}
nonisolated struct ModelLicense: Codable, Equatable, Sendable {
    let identifier: String
    let url: URL
    let distributionNotes: String
}
nonisolated struct HandyModelBenchmark: Codable, Equatable, Sendable {
    let errors: [String: Double]
    let rtf: Double
    func grade(_ language: String) -> String? {
        guard let error = errors[language] else { return nil }
        if error >= 30 { return "F" }; if error >= 20 { return "D" }
        let (letter, ceiling): (String, Double) = error < 5 ? ("A", 5) : error < 10 ? ("B", 10) : ("C", 20)
        let step = pow(2.0, 1.0 / 3.0)
        return letter + (error < ceiling / (step * step) ? "+" : error < ceiling / step ? "" : "−")
    }
    var speedLevel: Int { [1.5, 3, 5, 10, 20].filter { 30 / rtf < $0 }.count }
}
nonisolated struct LocalModelDescriptor: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let version: String
    let runtime: String
    let integration: ModelIntegrationStatus
    let artifact: ModelArtifact
    let license: ModelLicense
    let languages: [String]
    let modes: [TranscriptionMode]
    /// nil means app-level offline behavior has not yet been verified.
    let offlineAfterInstall: Bool?
    let timing: String
    let hardware: ModelEvidence
    let speed: ModelEvidence
    let quality: ModelEvidence
    var handyBenchmark: HandyModelBenchmark? = nil
    var catalogRole: String? = nil
    var handyModelID: String? = nil

    var isTranscriptionModel: Bool { catalogRole == nil || catalogRole == "asr" }

    static func baseLanguage(_ tag: String) -> String {
        tag.replacingOccurrences(of: "_", with: "-").split(separator: "-")
            .first.map(String.init)?.lowercased() ?? tag.lowercased()
    }

    var supportedLanguageCodes: Set<String> {
        Set(languages.map(Self.baseLanguage)).subtracting(["und"])
    }

    func supportsLanguage(_ tag: String) -> Bool {
        supportedLanguageCodes.contains(Self.baseLanguage(tag))
    }

    /// Compare base languages so regional variants do not inflate coverage.
    static func sortedByLanguageSupport(
        _ models: [Self], preferredLanguages: [String]
    ) -> [Self] {
        let preferred = Set(preferredLanguages.map(baseLanguage)).subtracting(["und"])
        return models.sorted { lhs, rhs in
            let left = lhs.supportedLanguageCodes, right = rhs.supportedLanguageCodes
            let leftMatches = left.intersection(preferred).count
            let rightMatches = right.intersection(preferred).count
            if leftMatches != rightMatches { return leftMatches > rightMatches }
            if left.count != right.count { return left.count > right.count }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    func validate(allowedDownloadHosts: Set<String>) throws {
        func safeComponent(_ value: String) -> Bool {
            !value.isEmpty && value != "." && value != ".." && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 || $0 == 46
            }
        }
        guard safeComponent(id), !name.isEmpty, safeComponent(version), !runtime.isEmpty,
              !license.identifier.isEmpty, !license.distributionNotes.isEmpty,
              !languages.isEmpty, !modes.isEmpty, Set(modes).count == modes.count,
              !timing.isEmpty else { throw CatalogError.invalidModel }
        let artifact = self.artifact
        guard !artifact.fileName.isEmpty, artifact.fileName != ".", artifact.fileName != "..",
              !artifact.fileName.contains("/"), !artifact.fileName.contains("\\"), !artifact.fileName.utf8.contains(0),
              artifact.sizeBytes > 0, artifact.sha256.count == 64,
              artifact.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw CatalogError.invalidArtifact }
        let url = artifact.downloadURL
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              allowedDownloadHosts.contains(host), (url.port == nil || url.port == 443), url.user == nil, url.password == nil, url.fragment == nil,
              url.query == nil, url.pathComponents.contains(version), url.lastPathComponent == artifact.fileName,
              license.url.scheme?.lowercased() == "https" else { throw CatalogError.untrustedURL }
        for evidence in [hardware, speed, quality] {
            guard !evidence.description.isEmpty,
                  evidence.kind == .unknown || evidence.sourceURL != nil || !(evidence.reference ?? "").isEmpty else { throw CatalogError.invalidModel }
            if let source = evidence.sourceURL, source.scheme?.lowercased() != "https" { throw CatalogError.untrustedURL }
        }
    }
}
