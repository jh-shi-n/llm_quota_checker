import Foundation
import QuotaCore
import QuotaInfrastructure
import ProviderCodex
import ProviderClaude
import QuotaFeatures

@MainActor
final class AppContainer {
    var activeProbes: [String: Task<UsageWindowProbeResult, Never>] = [:]
    var runningProbes: [String: UUID] = [:]
    let probeRunner = UsageWindowProbeLiveProcessRunner(catalogCache: ModelCatalogCache())
    let sources: SessionSources
    let claude = ClaudeQuotaService()
    let serviceStatus = OpenAIServiceStatusStore()
    let preferences: PreferencesStore
    let accounts: AccountSnapshotStore
    let check: AccountSetupChecker

    init() {
        let database = AppDatabase(url: AppPaths.defaultDatabaseURL)
        let services = DashboardServices(
            tokens: AccountTokenUsageStore(repository: SQLiteAccountTokenUsageStore(database: database)),
            statuses: [.codex: serviceStatus, .claude: OpenAIServiceStatusStore(fetch: ClaudeServiceStatusClient.fetch)]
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
        let sources = SessionSources(factories: [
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
    }
}
