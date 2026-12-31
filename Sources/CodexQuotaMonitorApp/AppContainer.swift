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
    lazy var modelCatalog = PingModelCatalogCache(executable: { id in
        switch id {
        case .codex: CodexLocator().locate()
        case .antigravity: AntigravityAdapter.executableURL()
        default: nil
        }
    }, fetch: { [probeRunner] id in
        switch id {
        case .codex: await probeRunner.bundledModelSlugs(refresh: true)
        case .antigravity: await AntigravityAdapter.modelSlugs()
        default: []
        }
    })
    let sources: SessionSources
    let disconnect: [ProviderID: @Sendable () -> Void]
    let claude = ClaudeQuotaService()
    let serviceStatus = OpenAIServiceStatusStore()
    let preferences: PreferencesStore
    let updateSettings: UpdateSettingsTransaction?
    let accounts: AccountSnapshotStore
    let check: AccountSetupChecker

    init() {
        let database = AppDatabase(url: AppPaths.defaultDatabaseURL)
        let services = DashboardServices(
            tokens: AccountTokenUsageStore(repository: SQLiteAccountTokenUsageStore(database: database)),
            probes: UsageWindowProbeStore(repository: SQLitePingHistoryStore(database: database)),
            statuses: [
                .codex: serviceStatus,
                .claude: OpenAIServiceStatusStore(fetch: ClaudeServiceStatusClient.fetch),
                .antigravity: OpenAIServiceStatusStore(fetchSnapshot: {
                    let report = try await GeminiAPIStatus.fetch()
                    return .init(checkedAt: Date(), serviceNames: report.services, overallStatus: report.status.rawValue)
                }, minimumRefreshInterval: 300)
            ]
        )
        let live = AppConfigurationFile(fileURL: AppConfigurationFile.defaultFileURL)
        let staging = AppUpdateState.launchNonce.map { UpdateSettingsTransaction(live: live, nonce: $0) }
        self.updateSettings = staging
        let settings: any SettingsRepository = staging.map { $0 as any SettingsRepository } ?? live
        preferences = PreferencesStore(
            services: services,
            configurationFile: settings,
            quotaStore: SQLiteQuotaSnapshotStore(database: database)
        )
        let codex = CodexQuotaService()
        let probes = UsageWindowProbeService(processRunner: probeRunner)
        let history = LocalUsageHistory(database: database)
        var reader = ClaudeTokenUsageProvider()
        reader.history = history
        let tokenReader = reader
        let codexSessions = SQLiteSessionActivityProvider()
        let claudeSessions = ClaudeSessionActivityProvider()
        let antigravity = AntigravityLocalData()
        disconnect = [.antigravity: { antigravity.signedOut() }]
        let sources = SessionSources(factories: [
            .antigravity: {
                var adapter = AntigravityAdapter(config: $0, local: antigravity)
                adapter.history = history
                return adapter
            },
            .codex: { CodexAdapter(config: $0, quota: codex, probes: probes, sessions: codexSessions) },
            .claude: { [claude] in ClaudeAdapter(config: $0, quota: claude, tokens: tokenReader, sessions: claudeSessions) }
        ])
        self.sources = sources
        accounts = AccountSnapshotStore(configs: preferences.accountConfigs, preferencesStore: preferences,
                                        claudeCacheService: claude, networkState: .pending,
                                        loginAwareLoader: { config, onLogin in
            guard let adapter = sources.adapter(for: config) else { return .notConfigured(id: config.id) }
            if let current = adapter as? AntigravityAdapter {
                return await current.fetchQuota(onLogin: onLogin)
            }
            return await adapter.fetchQuota()
        })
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
            let links = await LinkedSessions.read(config: config, visible: visible)
            guard !Task.isCancelled, preferences.linkedSessions, accounts.configs.contains(config),
                  accounts.state(for: account.id)?.configurationGeneration == account.configurationGeneration else { return [:] }
            return links
        }
    }
}
