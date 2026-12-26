import Foundation

public struct PingModelCatalog: Equatable, Sendable {
    public let models: [String]
    public let stale: Bool

    public init(_ models: [String] = [], stale: Bool = false) {
        self.models = models
        self.stale = stale
    }
}

public enum CatalogRequest: Sendable { case cached, refresh }
public typealias PingCatalogLoader = @Sendable (ProviderID, [UUID], CatalogRequest) async -> PingModelCatalog
