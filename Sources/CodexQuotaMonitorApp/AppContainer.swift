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
        let sources = SessionSources(factories: [
            .antigravity: { AntigravityAdapter(config: $0, local: antigravity) },
            .codex: { CodexAdapter(config: $0, quota: codex, probes: probes, sessions: codexSessions) },
            .claude: { [claude] in ClaudeAdapter(config: $0, quota: claude, tokens: tokenReader, sessions: claudeSessions) }
        ])
        self.sources = sources
        check = { config in
            guard let adapter = sources.adapter(for: config) else { return .notConfigured(id: config.id) }
            return await adapter.verify()
        }
        accounts = AccountSnapshotStore(configs: preferences.accountConfigs, preferencesStore: preferences,
                                claudeCacheService: claude) { config in
            guard let adapter = sources.adapter(for: config) else { return .notConfigured(id: config.id) }
            return await adapter.fetchQuota()
        }
        services.linkedSessionLoader = { [weak preferences, weak accounts] account, visible in
            guard let preferences, preferences.linkedSessions, let accounts,
                  let config = accounts.configs.first(where: { $0.id == account.id }), config.isConfigured,
                  config.provider == account.provider, config.connectionID == account.connectionID,
                  accounts.state(for: account.id)?.configurationGeneration == account.configurationGeneration else { return [:] }
            let links = await LinkedSessions.read(config: config, visible: visible)
            guard !Task.isCancelled, preferences.linkedSessions, accounts.configs.contains(config),
                  accounts.state(for: account.id)?.configurationGeneration == account.configurationGeneration else { return [:] }
            return links
        }
    }
}
