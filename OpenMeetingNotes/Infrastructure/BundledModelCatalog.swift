import Foundation

nonisolated struct BundledModelCatalog: ModelCatalogProviding {
    let url: URL
    let allowedHosts: Set<String>
    init(url: URL, allowedHosts: Set<String> = ["huggingface.co"]) {
        self.url = url
        self.allowedHosts = allowedHosts
    }
    func load() throws -> ModelCatalog {
        let data = try Data(contentsOf: url)
        let catalog = try JSONDecoder().decode(ModelCatalog.self, from: data)
        try catalog.validate(allowedDownloadHosts: allowedHosts)
        return catalog
    }
}
