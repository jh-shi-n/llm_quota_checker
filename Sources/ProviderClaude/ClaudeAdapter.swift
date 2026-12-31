import QuotaCore

public struct ClaudeAdapter: ProviderAdapter {
    public let config: AccountConfig
    let quota: ClaudeQuotaService
    private let tokens: ClaudeTokenUsageProvider
    private let sessions: ClaudeSessionActivityProvider

    public init(config: AccountConfig, quota: ClaudeQuotaService, tokens: ClaudeTokenUsageProvider,
                sessions: ClaudeSessionActivityProvider) {
        self.config = config
        self.quota = quota
        self.tokens = tokens
        self.sessions = sessions
    }

    public func fetchQuota() async -> AccountSnapshot {
        let result = await quota.state(for: config)
        if let identity = result.verifiedLoginID, result.status == .normal, !Task.isCancelled {
            _ = try? await tokens.history?.observe(config, identity: identity)
        } else {
            await tokens.history?.interrupt(config)
        }
        return result
    }

    public func sessionActivity() async -> SessionActivitySnapshot {
        await sessions.snapshot(accountID: config.id, home: config.home)
    }

    public func tokenUsage(expectedEmail: String?) async -> Result<AccountTokenUsage, CodexQuotaServiceError> {
        await tokens.fetch(for: config, expectedEmail: expectedEmail)
    }
}
