import Foundation
import QuotaCore
import QuotaInfrastructure
import ProviderCodex
import ProviderClaude
import ProviderAntigravity
import QuotaFeatures

@MainActor
final class AppContainer {
    var activeProbes: [String: Task<UsageWindowProbeResult, Never>] = [:]
    var runningProbes: [String: UUID] = [:]
    let probeRunner = UsageWindowProbeLiveProcessRunner(catalogCache: ModelCatalogCache())
    private var readers: [String: AccountRolloutReader] = [:]
    private var owners: [String: String] = [:]
    private var ownerConfigs: [String: AccountConfig] = [:]
    private(set) var switches: [String: Date] = [:]

    func updateOwners(_ states: [AccountSnapshot]) {
        for state in states {
            let id = state.id
            let config = accounts.configs.first { $0.id == id && $0.isConfigured }
            // An account change inside the same home differs from replacing the slot itself.
            if ownerConfigs[id] != config {
                if ownerConfigs[id] != nil { preferences.services.probes.invalidate(accountID: id) }
                readers[id] = nil
                owners[id] = nil
                switches[id] = nil
                ownerConfigs[id] = config
            }
            guard let config, config.provider == state.provider, config.connectionID == state.connectionID,
                  state.status == .normal || state.status == .loginRequired || state.status == .notConfigured else { continue }
            let next = state.status == .normal ? state.ownerKey : nil
            if let previous = owners[id], previous != next {
                readers[id] = nil
                preferences.services.probes.invalidate(accountID: id)
                if next != nil {
                    switches[id] = min(config.loginModifiedAt ?? Date(), Date())
                }
            }
            // A pending re-login is not evidence of a different owner.
            if state.status == .notConfigured {
                owners[id] = nil
                switches[id] = nil
            } else if let next {
                owners[id] = next
            }
        }
    }

    func reader(_ id: String) -> AccountRolloutReader {
        if let reader = readers[id] { return reader }
        let reader = AccountRolloutReader()
        readers[id] = reader
        return reader
    }

    let sources: SessionSources
    let disconnect: [ProviderID: @Sendable () -> Void]
    let claude = ClaudeQuotaService()
    let serviceStatus = OpenAIServiceStatusStore()
    let preferences: PreferencesStore
    let accounts: AccountSnapshotStore
    let check: AccountSetupChecker

    init() {
        let database = AppDatabase(url: AppPaths.defaultDatabaseURL)
        let services = DashboardServices(
            tokens: AccountTokenUsageStore(repository: SQLiteAccountTokenUsageStore(database: database)),
            statuses: [
                .codex: serviceStatus,
                .claude: OpenAIServiceStatusStore(fetch: ClaudeServiceStatusClient.fetch),
                .antigravity: OpenAIServiceStatusStore(fetchSnapshot: {
                    let report = try await GeminiAPIStatus.fetch()
                    return .init(checkedAt: Date(), serviceNames: report.services, overallStatus: report.status.rawValue)
                }, minimumRefreshInterval: 300)
            ]
        )
        preferences = PreferencesStore(
            services: services,
            configurationFile: AppConfigurationFile(fileURL: AppConfigurationFile.defaultFileURL),
            quotaStore: SQLiteQuotaSnapshotStore(database: database)
        )
        let codex = CodexQuotaService()
        let probes = UsageWindowProbeService(processRunner: probeRunner)
        let tokenReader = ClaudeTokenUsageProvider()
        let codexSessions = SQLiteSessionActivityProvider()
        let claudeSessions = ClaudeSessionActivityProvider()
        let antigravity = AntigravityLocalData()
        disconnect = [.antigravity: { antigravity.signedOut() }]
        let sources = SessionSources(access: SessionAccess(), factories: [
            .antigravity: { AntigravityAdapter(config: $0, local: antigravity) },
            .codex: { CodexAdapter(config: $0, quota: codex, probes: probes, sessions: codexSessions) },
            .claude: { [claude] in ClaudeAdapter(config: $0, quota: claude, tokens: tokenReader, sessions: claudeSessions) }
        ])
        self.sources = sources
        accounts = AccountSnapshotStore(configs: preferences.accountConfigs, preferencesStore: preferences,
                                claudeCacheService: claude, networkState: .pending) { config in
            guard let adapter = sources.adapter(for: config) else { return .notConfigured(id: config.id) }
            return await adapter.fetchQuota()
        }
        check = { [weak accounts] config in
            guard await accounts?.canRefresh == true else {
                return AccountSnapshot(id: config.id, status: .offline, errorMessage: "네트워크 연결 후 다시 확인해 주세요.",
                                       provider: config.provider)
            }
            guard let adapter = sources.adapter(for: config) else { return .notConfigured(id: config.id) }
            return await adapter.verify()
        }
        services.tokens.canRefresh = { [weak accounts] in accounts?.canRefresh == true }
        for status in services.statuses.values {
            status.canRefresh = { [weak accounts] in accounts?.canRefresh == true }
        }
        services.linkedSessionLoader = { [weak preferences, weak accounts] account, visible in
            guard let preferences, preferences.linkedSessions, let accounts,
                  let config = accounts.configs.first(where: { $0.id == account.id }), config.isConfigured,
                  config.provider == account.provider, config.connectionID == account.connectionID,
                  accounts.state(for: account.id)?.configurationGeneration == account.configurationGeneration else { return [:] }
            guard let current = accounts.state(for: account.id), AccountIdentityGuard.accept(current, for: account) else { return [:] }
            let epoch = sources.access.revision
            let links = await LinkedSessions.read(config: config, visible: visible, sources: sources,
                                                  registered: preferences.monitoredAccounts)
            guard !Task.isCancelled, preferences.linkedSessions, sources.access.revision == epoch, accounts.configs.contains(config),
                  accounts.state(for: account.id)?.configurationGeneration == account.configurationGeneration else { return [:] }
            return links
        }
    }
}
