import Foundation
import QuotaCore
import ProviderCodex
import ProviderClaude
import ProviderAntigravity

/// Both polling paths must agree on the registered login before and after I/O.
@MainActor
final class SessionAccess {
    struct Grant: Equatable, Sendable {
        let config: AccountConfig
        let generation: Int
        let email: String
        let owner: String?
        let revision: String?
        let switchedAt: Date?
    }
    private(set) var grants: [String: Grant] = [:]
    private(set) var grantIDs: [String: UUID] = [:]
    private(set) var revision = 0

    func update(states: [AccountSnapshot], configs: [AccountConfig], switches: [String: Date]) -> Set<String> {
        var next: [String: Grant] = [:]
        for state in states {
            guard let config = configs.first(where: { $0.id == state.id && $0.isConfigured }),
                  config.connectionID == state.connectionID, config.provider == state.provider,
                  let email = state.email, !email.isEmpty,
                  state.loginExpiresAt.map({ $0 > Date() }) ?? true else { continue }
            let grant = Grant(config: config, generation: state.configurationGeneration, email: email,
                              owner: state.ownerKey, revision: state.loginRevision, switchedAt: switches[state.id])
            // A failed remote quota read must not revoke a still verified local login.
            // An offline cache alone cannot establish a new grant.
            let canRetain = [.loading, .offline, .timeout, .error].contains(state.status) && grants[state.id] == grant
            guard state.status == .normal || canRetain else { continue }
            if config.provider == .codex {
                guard state.ownerKey != nil, let revision = state.loginRevision,
                      revision == config.loginRevision else { continue }
            }
            next[state.id] = grant
        }
        let changed = Set(grants.keys).union(next.keys).filter { grants[$0] != next[$0] }
        if !changed.isEmpty { revision += 1 }
        for id in changed {
            grantIDs[id] = next[id] == nil ? nil : UUID()
        }
        grants = next
        return changed
    }
}

struct SessionSources: SessionActivityProvider {
    let access: SessionAccess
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
        await snapshot(accountID: accountID, home: home, provider: provider, forAccountDetail: false)
    }

    func snapshot(accountID: String, home: URL, provider: AccountProvider,
                  forAccountDetail: Bool) async -> SessionActivitySnapshot {
        let missing = SessionActivitySnapshot.unavailable(accountID: accountID)
        guard let grantID = await access.grantIDs[accountID],
              let grant = await access.grants[accountID], grant.config.home == home,
              grant.config.provider == provider, provider.capabilities.sessionActivity != nil else { return missing }
        var result: SessionActivitySnapshot
        switch provider {
        case .codex:
            guard let owner = grant.owner, grant.config.loginRevision == grant.revision else { return missing }
            result = await SQLiteSessionActivityProvider(verifiedOwner: owner,
                switchedAt: grant.switchedAt, forAccountDetail: forAccountDetail).snapshot(accountID: accountID, home: home)
        case .claude:
            result = ClaudeSessionActivityProvider().read(accountID: accountID, home: home,
                                                           verifiedEmail: grant.email)
        case .antigravity:
            guard let source = adapter(for: grant.config) as? AntigravityAdapter else { return missing }
            result = await source.sessions(verifiedEmail: grant.email)
        default: return missing
        }
        result.grantID = grantID
        guard !Task.isCancelled, grant.config.loginRevision == grant.revision,
              await access.grantIDs[accountID] == grantID, await access.grants[accountID] == grant else { return missing }
        return result
    }
}
