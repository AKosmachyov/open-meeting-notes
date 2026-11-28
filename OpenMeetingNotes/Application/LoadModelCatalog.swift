import Foundation

protocol ModelCatalogProviding: Sendable {
    nonisolated func load() throws -> ModelCatalog
}

nonisolated struct LoadModelCatalog: Sendable {
    let provider: any ModelCatalogProviding
    func callAsFunction() throws -> ModelCatalog { try provider.load() }
}
