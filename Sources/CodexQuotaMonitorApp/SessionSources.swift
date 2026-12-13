import Foundation
import QuotaCore

struct SessionSources: SessionActivityProvider {
    let factories: [ProviderID: @Sendable (AccountConfig) -> any ProviderAdapter]

    func adapter(for config: AccountConfig) -> (any ProviderAdapter)? {
        guard config.isConfigured else { return nil }
        return factories[config.provider]?(config)
    }

    func snapshot(accountID: String, home: URL) async -> SessionActivitySnapshot {
        guard let provider = ProviderRegistry.detect(home).first else { return .unavailable(accountID: accountID) }
        return await snapshot(accountID: accountID, home: home, provider: provider)
    }

    func snapshot(accountID: String, home: URL, provider: AccountProvider) async -> SessionActivitySnapshot {
        let config = AccountConfig(id: accountID, home: home, position: .left, provider: provider)
        guard let adapter = adapter(for: config), provider.capabilities.sessionActivity != nil else {
            return .unavailable(accountID: accountID)
        }
        return await adapter.sessionActivity()
    }
}
