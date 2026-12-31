import QuotaCore

public struct CodexAdapter: ProviderAdapter, ResetCreditCapability, WindowAnchorCapability {
    public let config: AccountConfig
    private let quota: CodexQuotaService
    private let probes: UsageWindowProbeService
    private let sessions: SQLiteSessionActivityProvider

    public init(config: AccountConfig, quota: CodexQuotaService, probes: UsageWindowProbeService,
                sessions: SQLiteSessionActivityProvider) {
        self.config = config
        self.quota = quota
        self.probes = probes
        self.sessions = sessions
    }

    public var resetCredits: (any ResetCreditCapability)? { self }
    public var windowAnchor: (any WindowAnchorCapability)? { self }

    public func fetchQuota() async -> AccountSnapshot { await quota.state(for: config) }

    public func sessionActivity() async -> SessionActivitySnapshot {
        await sessions.snapshot(accountID: config.id, home: config.home)
    }

    public func tokenUsage(expectedEmail: String?) async -> Result<AccountTokenUsage, CodexQuotaServiceError> {
        guard let expectedEmail, !expectedEmail.isEmpty else { return .failure(.loginRequired) }
        let result = await quota.fetchTokenUsage(for: config)
        if case let .success(usage) = result, usage.accountEmail != expectedEmail {
            return .failure(.accountChanged)
        }
        return result
    }

    public func consume(creditID: String, key: String, expected: AccountSnapshot) async -> Result<ResetCreditOutcome, CodexQuotaServiceError> {
        guard !Task.isCancelled, config.connectionID == expected.connectionID,
              config.id == expected.id, config.provider == expected.provider else { return .failure(.accountChanged) }
        return await quota.consumeResetCredit(for: config, creditID: creditID, idempotencyKey: key, expectedEmail: expected.email)
    }

    public func ping(selection: PingModelSelection, expected: AccountSnapshot) async -> UsageWindowProbeResult {
        await probes.probe(config, selection: selection, expected: expected)
    }
}
