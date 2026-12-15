import QuotaCore
import QuotaInfrastructure
import ProviderCodex
import QuotaFeatures
import QuotaUI
// 목적: 계정 표시 설정과 한도·토큰 집계·활동 서비스의 앱 통합
// 이용처: macOS 메뉴 막대 및 노치 모니터
// 사용방법: 앱 실행 후 설정에서 표시 계정과 순서 선택
// 실행 예시: swift run CodexQuotaMonitor
@preconcurrency import AppKit
import Combine
import Darwin
import Network
import SwiftUI


@main
enum CodexQuotaMonitorEntryPoint {
    /// SwiftUI·계정 서비스 생성 전 획득하고 앱 수명 동안 유지하는 실행 잠금
    @MainActor static let instanceLock = CodexQuotaMonitorAppDelegate.acquireInstanceLock()
    /// macOS 14의 Settings Scene 생성 충돌을 기존 AppKit 수명주기로 우회
    @MainActor
    static func main() {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--claude-quota-capture" {
            return
        }
        DiagnosticLogContext.destination.sink = DiagnosticLogger.shared
        do { try AppStartupValidator.validate() }
        catch {
            let failure = (error as? AppOperationFailure) ?? AppOperationFailure(.unexpected, "앱 초기화에 실패했습니다.", underlying: error)
            failure.record()
            AppErrorPresenter.present(title: "앱을 실행하지 못했습니다", message: failure.userMessage, failure: failure)
            DiagnosticLogger.shared.flush(timeout: 1)
            exit(EXIT_FAILURE)
        }
        _ = instanceLock
        if #available(macOS 15.0, *) {
            CodexQuotaMonitorApp.main()
        } else {
            let application = NSApplication.shared
            let delegate = CodexQuotaMonitorAppDelegate()
            application.delegate = delegate
            withExtendedLifetime(delegate) {
                application.run()
            }
        }
    }
}

/// macOS 15 이상에서 앱 메뉴의 설정 Scene 제공
struct CodexQuotaMonitorApp: App {
    @NSApplicationDelegateAdaptor(CodexQuotaMonitorAppDelegate.self)
    private var appDelegate: CodexQuotaMonitorAppDelegate

    var body: some Scene {
        // 앱 메뉴와 노치 설정 동작에서 공통 설정 콘텐츠 사용
        Settings {
            appDelegate.makeSettingsView()
        }
        .defaultSize(SettingsView.defaultWindowSize)
    }
}

@MainActor
final class CodexQuotaMonitorAppDelegate: NSObject, NSApplicationDelegate {
    private let instanceLock: AppInstanceLock
    let container: AppContainer
    let preferences: PreferencesStore
    let accountStore: AccountSnapshotStore
    /// 할당량 조회에 동반하여 갱신하는 네 계정 공용 서비스 상태
    let serviceStatus: OpenAIServiceStatusStore
    let appUpdates: AppUpdateStore
    let quotaResetNotifications: QuotaResetNotificationService
    let quotaMonitoring: QuotaMonitoringController
    var terminating = false
    lazy var resetTime = ResetTimeService(
        checks: quotaMonitoring.checks,
        probe: { [weak self] account in
            guard let self else { return AccountDashboardDefaults.unavailableProbe(accountID: account.id, category: .notConfigured) }
            return await self.preferences.services.probes.runAutomatic(for: account) { account in
                await self.runUsageWindowProbe(account, automatic: true)
            }
        },
        scheduled: { [weak self] alert in
            guard let self else { return }
            await self.quotaResetNotifications.delivery.notifyScheduled(
                alert, displayName: self.preferences.displayName(for: alert.accountID)
            )
        },
        failed: { [weak self] alert in
            guard let self else { return }
            await self.quotaResetNotifications.delivery.notifyAutomaticPingFailure(
                alert, displayName: self.preferences.displayName(for: alert.accountID)
            )
        }
    )

    func reconcileResets(_ states: [AccountSnapshot]) {
        guard accountStore.canRefresh else {
            resetTime.reconcile(states: [], reminderMinutes: preferences.resetReminderMinutes, pingProviders: [])
            return
        }
        let enabled = Set(states.map(\.provider).filter { preferences.automaticPingEnabled(for: $0) })
        resetTime.reconcile(states: states, reminderMinutes: preferences.resetReminderMinutes,
                            pingProviders: quotaMonitoring.isStarting ? [] : enabled)
    }

    let launchAtLoginService: LaunchAtLoginService
    let sessionActivityProvider: SessionSources
    let sessionActivityToastQueue: SessionActivityToastQueue
    let sessionActivityMonitor: SessionActivityMonitor
    let notchLayoutManager: NotchLayoutManager
    let lifecycleCoordinator: AppLifecycleCoordinator

    let sessionActivityDelivery: SessionActivityToastDeliveryGate
    var fallbackSettingsWindow: NSWindow?
    var accountSetupWindow: NSWindow?
    var accountSetupModel: AccountSetupModel?
    var statesCancellable: AnyCancellable?
    var activityToastCancellable: AnyCancellable?
    var wakeObserver: NSObjectProtocol?
    var hiddenAccountsStatusItem: NSStatusItem?
    var emptyAccountsPopover: NSPopover?
    var quotaSnapshotCleanupTask: Task<Void, Never>?

    /// 설정과 계정 서비스 초기화 및 표시·갱신 콜백 연결
    override init() {
        self.instanceLock = CodexQuotaMonitorEntryPoint.instanceLock
        self.appUpdates = AppUpdateStore()
        let container = AppContainer()
        self.container = container
        let preferences = container.preferences
        let serviceStatus = container.serviceStatus
        let accountStore = container.accounts
        let quotaMonitoring = QuotaMonitoringController(store: accountStore, preferences: preferences)
        let pathMonitor = NWPathMonitor()
        accountStore.pathIsSatisfied = { pathMonitor.currentPath.status == .satisfied }
        let launchAtLoginService = LaunchAtLoginService()
        let sessionActivityProvider = container.sources
        let sessionActivityToastQueue = SessionActivityToastQueue(
            durationSeconds: preferences.activityNotificationDurationSeconds
        )
        let sessionActivityDelivery = SessionActivityToastDeliveryGate(
            queue: sessionActivityToastQueue
        )
        let quotaResetNotifications = QuotaResetNotificationService { fallback in
            let visible = preferences.visibleAccounts(accountStore.states)
            guard let index = visible.firstIndex(where: { $0.id == fallback.accountID }) else { return }
            let windows = fallback.windowTitles.joined(separator: " · ")
            sessionActivityDelivery.deliver(SessionActivityTransition(
                accountID: fallback.accountID,
                side: index < SlotLayout.perSide ? .left : .right,
                sessionID: fallback.id,
                agentLabel: "할당량 리셋 알림",
                taskName: fallback.isFailure || fallback.isScheduleChange ? windows : "\(windows) 조기 초기화",
                status: fallback.isFailure ? .error : .completed
            ))
        }
        let sessionActivityMonitor = SessionActivityMonitor(
            accounts: preferences.monitoredAccounts,
            provider: sessionActivityProvider,
            onTransition: { transition in
                guard let index = preferences.visibleAccounts(accountStore.states)
                    .firstIndex(where: { $0.id == transition.accountID })
                else { return }
                guard let grant = container.sources.access.grants[transition.accountID],
                      let grantID = transition.grantID, grantID == container.sources.access.grantIDs[transition.accountID],
                      let id = transition.sessionID else { return }
                var notice = SessionActivityTransition(
                    accountID: transition.accountID,
                    side: index < SlotLayout.perSide ? .left : .right,
                    sessionID: SessionOwner.key(user: id, workspace: transition.accountID),
                    agentLabel: transition.agentLabel == nil ? nil : "하위 세션",
                    taskName: nil,
                    status: transition.status,
                    sessionTitle: grant.config.provider.displayName,
                    turnID: SessionOwner.key(user: transition.turnID, workspace: transition.accountID)
                )
                notice.grantID = grantID
                notice.agentKey = transition.agentKey
                sessionActivityDelivery.deliver(notice)
            }
        )
        let notchLayoutManager = NotchLayoutManager(serviceStatus: serviceStatus, tokenUsagePreferences: preferences)

        self.preferences = preferences
        self.accountStore = accountStore
        self.serviceStatus = serviceStatus
        self.quotaResetNotifications = quotaResetNotifications
        self.quotaMonitoring = quotaMonitoring
        self.launchAtLoginService = launchAtLoginService
        self.sessionActivityProvider = sessionActivityProvider
        self.sessionActivityToastQueue = sessionActivityToastQueue
        self.sessionActivityMonitor = sessionActivityMonitor
        self.notchLayoutManager = notchLayoutManager
        self.sessionActivityDelivery = sessionActivityDelivery

        self.lifecycleCoordinator = AppLifecycleCoordinator(
            actions: AppLifecycleActions(
                activateAccessory: {
                    NSApp.setActivationPolicy(.accessory)
                },
                renderLoading: {
                    let visible = preferences.visibleAccounts(accountStore.states)
                    notchLayoutManager.update(
                        leftAccounts: QuotaClusterView.splitVisibleAccounts(visible, side: .left),
                        rightAccounts: QuotaClusterView.splitVisibleAccounts(visible, side: .right),
                        displayStyle: preferences.notchDisplayStyle,
                        showAccountLabels: preferences.showAccountLabels
                    )
                },
                startObservers: {
                    notchLayoutManager.startObservingScreenChanges()
                },
                showPanels: {
                    notchLayoutManager.show()
                },
                startRefresh: {
                    pathMonitor.start(queue: .main)
                },
                stopRefresh: {
                    pathMonitor.cancel()
                    quotaMonitoring.stop()
                },
                hidePanels: {
                    notchLayoutManager.hide()
                },
                stopObservers: {
                    notchLayoutManager.stopObservingScreenChanges()
                },
                relayout: {
                    _ = notchLayoutManager.screenDidChange()
                },
                refreshNow: {
                    await quotaMonitoring.checks.refreshAll()
                },
                restartRefresh: { minutes in
                    quotaMonitoring.restart(minutes: minutes)
                },
                reconfigurePaths: { paths in
                    let generation = sessionActivityDelivery.pause()
                    // 경로가 달라진 슬롯만 동기 무효화하여 다른 계정의 기록 보존
                    let previousHomes = Self.configuredHomes(for: accountStore.configs)
                    let nextHomes = Self.configuredHomes(for: preferences.accountConfigs)
                    for accountID in Set(previousHomes.keys).union(nextHomes.keys) {
                        if previousHomes[accountID] != nextHomes[accountID] {
                            if let old = accountStore.configs.first(where: { $0.id == accountID && $0.isConfigured }) {
                                container.disconnect[old.provider]?()
                            }
                            preferences.services.probes.invalidate(accountID: accountID)
                            container.activeProbes.removeValue(forKey: accountID)?.cancel()
                            container.runningProbes[accountID] = nil
                        }
                    }
                    accountStore.reconfigure(preferences.accountConfigs)
                    Task { @MainActor in
                        await sessionActivityMonitor.reconfigure(
                            accounts: preferences.monitoredAccounts
                        )
                        sessionActivityDelivery.resume(generation: generation)
                    }
                },
                readLaunchAtLoginStatus: {
                    launchAtLoginService.status
                }
            )
        )
        super.init()

        // Receive the first path and all transitions in order on the main queue.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            MainActor.assumeIsolated {
                guard let self, !self.terminating else { return }
                self.quotaMonitoring.networkChanged(available: available)
            }
        }
        quotaMonitoring.onNetworkChange = { [weak self] available in
            guard let self else { return }
            if available {
                self.reconcileResets(self.accountStore.states)
                return
            }
            self.preferences.services.tokens.suspendForNetworkLoss()
            for store in self.preferences.services.statuses.values { store.cancel() }
            for probe in self.container.activeProbes.values { probe.cancel() }
            self.container.activeProbes.removeAll()
            self.container.runningProbes.removeAll()
            self.preferences.services.probes.cancelAll()
            if self.accountSetupModel?.phase == .checking { self.accountSetupModel?.cancelCheck() }
        }

        quotaMonitoring.onStartupFinished = { [weak self] in self?.resetTime.start() }

        preferences.onAutomaticRefreshChanged = { [weak self] enabled in
            guard let self else { return }
            self.quotaMonitoring.setEnabled(enabled)
        }

        preferences.onAutomaticResetPingChanged = { [weak self] enabled in
            guard let self else { return }
            self.reconcileResets(self.accountStore.states)
            if enabled, self.quotaResetNotifications.delivery.status.authorization == .notRequested {
                self.quotaResetNotifications.retryAuthorization()
            }
        }

        let statusStores = preferences.services.statuses
        accountStore.onQuotaRefreshStarted = { [weak self] in
            let providers = Set(self?.accountStore.configs.filter(\.isConfigured).map(\.provider) ?? [])
            for provider in providers { statusStores[provider]?.refresh() }
        }

        accountStore.onEarlyQuotaReset = { [weak self] reset in
            guard let self else { return }
            guard let permitted = reset.suppressingUnavailablePrimary(
                weeklyRemaining: self.accountStore.state(for: reset.accountID)?.secondaryRemainingPercent
            ) else { return }
            self.quotaResetNotifications.notify(permitted,
                displayName: self.preferences.displayName(for: reset.accountID))
        }

        activityToastCancellable = sessionActivityToastQueue.$currentLeft
            .combineLatest(sessionActivityToastQueue.$currentRight)
            .sink { [weak self] left, right in
                self?.notchLayoutManager.updateActivityToasts(left: left, right: right)
            }

        preferences.services.tokens.loader = { [weak self] account in
            guard let self,
                  let config = self.accountStore.configs.first(where: { $0.id == account.id }),
                  self.accountStore.state(for: account.id)?.configurationGeneration == account.configurationGeneration
            else { return .failure(.notConfigured) }
            guard let adapter = container.sources.adapter(for: config), config.provider.capabilities.tokenUsage != nil else {
                return .failure(.notConfigured)
            }
            let revision = config.loginRevision
            guard account.provider != .codex || (revision != nil && account.loginRevision == revision) else {
                return .failure(.accountChanged)
            }
            let result = await adapter.tokenUsage(expectedEmail: account.email)
            guard revision == config.loginRevision else { return .failure(.accountChanged) }
            guard self.accountStore.configs.first(where: { $0.id == account.id }) == config,
                  let current = self.accountStore.state(for: account.id),
                  AccountIdentityGuard.accept(current, for: account) else { return .failure(.cancelled) }
            if case let .success(snapshot) = result, let email = account.email, snapshot.accountEmail != email {
                return .failure(.accountChanged)
            }
            return result
        }

        preferences.services.tokens.localTodayIdentity = { [weak self] account in
            guard let self, let config = self.accountStore.configs.first(where: { $0.id == account.id }) else { return nil }
            return config.home.resolvingSymlinksInPath().path
        }
        preferences.services.tokens.localTodayLoader = { [weak self] account in
            guard let self,
                  let config = self.accountStore.configs.first(where: { $0.id == account.id }), config.provider.capabilities.tokenUsage == .serverAccount,
                  config.configuredHome != nil,
                  self.accountStore.state(for: account.id)?.configurationGeneration == account.configurationGeneration,
                  self.accountStore.state(for: account.id)?.email == account.email else { return nil }
            guard let owner = account.ownerKey, let revision = account.loginRevision,
                  revision == config.loginRevision,
                  self.accountStore.state(for: account.id)?.ownerKey == owner else {
                return TokenUsageSnapshot(generatedAt: Date(), dailyPoints: [], availability: .unavailable, error: .ownerUnverified)
            }
            let originalHome = config.home.resolvingSymlinksInPath()
            let snapshot = await self.container.reader(account.id).read(home: originalHome, owner: owner,
                switchedAt: self.container.switches[account.id])
            guard self.accountStore.configs.contains(config), !Task.isCancelled, revision == config.loginRevision,
                  let current = self.accountStore.state(for: account.id),
                  AccountIdentityGuard.accept(current, for: account),
                  originalHome == config.home.resolvingSymlinksInPath() else { return nil }
            return snapshot
        }

        let loadSessionActivity: SessionActivityLoader = { [weak self] account in
            guard let self else {
                return .unavailable(accountID: account.id)
            }
            return await self.loadSessionActivity(account)
        }
        notchLayoutManager.leftPanel.setSessionActivityLoader(loadSessionActivity)
        notchLayoutManager.rightPanel.setSessionActivityLoader(loadSessionActivity)

        let runUsageWindowProbe: UsageWindowProbeRunner = { [weak self] account in
            guard let self else {
                return AccountDashboardDefaults.unavailableProbe(
                    accountID: account.id,
                    category: .processFailure
                )
            }
            return await self.runUsageWindowProbe(account)
        }
        notchLayoutManager.setDashboardCallbacks(
            loadCachedTokenUsage: AccountDashboardDefaults.emptyTokenUsageLookup,
            refreshTokenUsage: AccountDashboardDefaults.unavailableTokenUsageRefresh,
            consumeResetCredit: { [weak self] account, creditID, attempt in
                guard let self else { return .failure(.cancelled) }
                return await self.consumeResetCredit(account, creditID: creditID, attempt: attempt)
            },
            runUsageWindowProbe: runUsageWindowProbe
        )

        notchLayoutManager.leftPanel.onRefresh = { [weak self] account in
            self?.refreshAccount(account.id)
        }
        notchLayoutManager.rightPanel.onRefresh = { [weak self] account in
            self?.refreshAccount(account.id)
        }
        notchLayoutManager.leftPanel.onSettings = { [weak self] in
            self?.openSettings()
        }
        notchLayoutManager.rightPanel.onSettings = { [weak self] in
            self?.openSettings()
        }

        statesCancellable = accountStore.$states.sink { [weak self] states in
            if let self, !self.preferences.settingsLoadFailed, self.preferences.persistenceError == nil {
                self.container.updateOwners(states)
                let changed = self.container.sources.access.update(states: states, configs: self.accountStore.configs,
                                                                   switches: self.container.switches)
                if !changed.isEmpty {
                    self.sessionActivityToastQueue.cancel(accountIDs: changed)
                    Task { await sessionActivityMonitor.invalidate(changed) }
                }
                self.preferences.services.tokens.restore(
                    accounts: states,
                    homes: Self.configuredHomes(for: self.accountStore.configs),
                    connectionIDs: self.preferences.connectionIDs
                )
            }
            self?.reconcileResets(states)
            self?.render(states: states)
        }
    }

    /// 설정·타이머 생성 전 중복 진입 차단 및 기존 앱 활성화
    fileprivate static func acquireInstanceLock() -> AppInstanceLock {
        let lock = AppInstanceLock(fileURL: AppConfigurationFile.defaultFileURL
            .deletingLastPathComponent().appendingPathComponent("instance.lock"))
        do {
            if try lock.acquire() { return lock }
            let identifier = Bundle.main.bundleIdentifier ?? AppUpdateInstaller.bundleIdentifier
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }) {
                running.activate(options: [])
            }
            exit(EXIT_SUCCESS)
        } catch {
            let failure = AppOperationFailure(.instanceLock, "앱 실행 잠금을 확보하지 못했습니다.", underlying: error)
            failure.record()
            let message = failure.userMessage
            FileHandle.standardError.write(Data(message.utf8))
            AppErrorPresenter.present(title: "앱을 실행하지 못했습니다", message: message, failure: failure)
            DiagnosticLogger.shared.flush(timeout: 1)
            exit(EXIT_FAILURE)
        }
    }

    /// 설정 순서의 표시 계정 배치 및 전체 숨김 시 설정 진입점 유지
    func render(states: [AccountSnapshot]) {
        let visible = preferences.visibleAccounts(states)
        sessionActivityToastQueue.configureDisplayedAccounts(visible.map(\.id))
        updateHiddenAccountsSettingsAccess(isHidden: visible.isEmpty)
        notchLayoutManager.update(
            leftAccounts: QuotaClusterView.splitVisibleAccounts(visible, side: .left),
            rightAccounts: QuotaClusterView.splitVisibleAccounts(visible, side: .right),
            displayStyle: preferences.notchDisplayStyle,
            showAccountLabels: preferences.showAccountLabels,
            accountDisplayNames: preferences.accountDisplayNames,
            onRefresh: { [weak self] account in
                self?.refreshAccount(account.id)
            },
            onSettings: { [weak self] in
                self?.openSettings()
            }
        )
    }

    /// 공용 새로고침에서 할당량 조회 후 최신 계정 식별자로 토큰 사용량 갱신
    private func refreshAccount(_ id: String) {
        guard accountStore.canRefresh, let account = accountStore.state(for: id),
              account.status != .offline, preferences.services.manualGate.allow(account) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.quotaMonitoring.checks.refresh(accountID: id)
            guard self.accountStore.canRefresh, let account = self.accountStore.state(for: id) else { return }
            await preferences.services.tokens.refresh(for: account, force: true)?.value
        }
    }

    private func loadSessionActivity(_ account: AccountSnapshot) async -> SessionActivitySnapshot {
        guard let config = accountStore.configs.first(where: { $0.id == account.id }), config.isConfigured,
              config.provider == account.provider, config.connectionID == account.connectionID else {
            return .unavailable(accountID: account.id)
        }
        let snapshot = await sessionActivityProvider.snapshot(accountID: config.id, home: config.home,
                                                              provider: config.provider, forAccountDetail: true)
        guard !Task.isCancelled, let current = accountStore.state(for: account.id),
              current.configurationGeneration == account.configurationGeneration,
              current.provider == account.provider, current.connectionID == account.connectionID,
              AccountIdentityGuard.accept(current, for: account) else {
            return .unavailable(accountID: account.id)
        }
        return snapshot
    }

    /// 확인한 계정 설정으로 리셋권 사용 후 서버 한도·잔여 개수 재조회
    private func consumeResetCredit(
        _ account: AccountSnapshot, creditID: String, attempt: String
    ) async -> Result<ResetCreditOutcome, CodexQuotaServiceError> {
        guard let config = accountStore.configs.first(where: { $0.id == account.id }),
              config.isConfigured, config.provider.capabilities.resetCredits,
              accountStore.state(for: account.id)?.configurationGeneration == account.configurationGeneration
        else { return .failure(.notConfigured) }
        guard !terminating, accountStore.canRefresh, let current = accountStore.state(for: account.id),
              current.status == .normal, account.status == .normal,
              AccountIdentityGuard.accept(current, for: account),
              let credits = container.sources.adapter(for: config)?.resetCredits else { return .failure(.accountChanged) }
        let result = await credits.consume(creditID: creditID, key: attempt, expected: account)
        if accountStore.configs.first(where: { $0.id == account.id }) == config,
           accountStore.state(for: account.id)?.configurationGeneration == account.configurationGeneration {
            _ = await quotaMonitoring.checks.observe(accountID: account.id)
        }
        return result
    }

    /// 선택 계정의 Ping 실행 후 새 한도 조회 및 Reset 변화 반환
    private func runUsageWindowProbe(
        _ account: AccountSnapshot, automatic: Bool = false
    ) async -> UsageWindowProbePresentationResult {
        guard !terminating, container.runningProbes[account.id] == nil else {
            return AccountDashboardDefaults.unavailableProbe(accountID: account.id, category: .alreadyRunning)
        }
        let ticket = UUID()
        container.runningProbes[account.id] = ticket
        defer { if container.runningProbes[account.id] == ticket { container.runningProbes[account.id] = nil } }
        guard let config = accountStore.configs.first(where: { $0.id == account.id }),
              config.isConfigured, config.provider.capabilities.windowAnchorPing,
              accountStore.state(for: account.id)?.configurationGeneration == account.configurationGeneration
        else {
            return AccountDashboardDefaults.unavailableProbe(
                accountID: account.id,
                category: .notConfigured
            )
        }

        // Ping 이전 조회 재사용을 막고 완료 이후 한도 조회 보장
        let generation = account.configurationGeneration
        let outcome = await quotaMonitoring.checks.observe(accountID: account.id)
        let refreshed = accountStore.state(for: account.id)
        if let failure = AccountDashboardDefaults.probePreflightFailure(
            expected: account, current: refreshed, outcome: outcome,
            cancelled: terminating || !accountStore.canRefresh || Task.isCancelled
                || container.runningProbes[account.id] != ticket || !accountStore.configs.contains(config)
        ) { return failure }
        guard let before = refreshed else { return AccountDashboardDefaults.unavailableProbe(accountID: account.id) }
        if automatic && !resetTime.stillNeedsPing(before) {
            let now = Date()
            return .init(result: .init(accountID: account.id, status: .cancelled, startedAt: now, completedAt: now))
        }
        guard let anchor = container.sources.adapter(for: config)?.windowAnchor else {
            return AccountDashboardDefaults.unavailableProbe(accountID: account.id, category: .notConfigured)
        }
        let selection: PingModelSelection = config.provider.capabilities.pingPolicy == .selectableModel
            ? preferences.pingModel : .automatic
        let task = Task {
            await anchor.ping(selection: selection, expected: before)
        }
        container.activeProbes[account.id] = task
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if container.runningProbes[account.id] == ticket { container.activeProbes[account.id] = nil }
        let isCurrent = !terminating && container.runningProbes[account.id] == ticket && generation == accountStore.state(for: account.id)?.configurationGeneration
            && accountStore.state(for: account.id).map { AccountIdentityGuard.accept($0, for: before) } == true
            && accountStore.configs.first(where: { $0.id == account.id }) == config
        guard result.isSuccess,
              isCurrent
        else {
            if !isCurrent {
                DiagnosticLogContext.record(.probeResultDiscarded, accountID: account.id,
                                            fields: [.reason: .identifier("configuration_changed")])
            }
            return UsageWindowProbePresentationResult(
                result: result,
                primaryResetBefore: before.primaryResetAt,
                secondaryResetBefore: before.secondaryResetAt,
                quotaRefreshSucceeded: result.isSuccess ? false : nil,
                isCurrentAccount: isCurrent
            )
        }
        preferences.services.probes.markConfirming(for: account)
        let confirmation = await resetTime.confirm(before)
        let didRefresh = confirmation.lastRefreshSucceeded
        let isStillCurrent = !terminating && container.runningProbes[account.id] == ticket && generation == accountStore.state(for: account.id)?.configurationGeneration
            && accountStore.configs.first(where: { $0.id == account.id }) == config
        let after = isStillCurrent ? confirmation.account : nil
        return UsageWindowProbePresentationResult(
            result: result,
            primaryResetBefore: before.primaryResetAt,
            primaryResetAfter: after?.primaryResetAt,
            secondaryResetBefore: before.secondaryResetAt,
            secondaryResetAfter: after?.secondaryResetAt,
            quotaRefreshSucceeded: didRefresh && isStillCurrent,
            refreshedAccount: after,
            isCurrentAccount: isStillCurrent && confirmation.isCurrentAccount,
            resetConfirmation: confirmation
        )
    }

    /// 제공자별 토큰 캐시 무효화를 위한 슬롯별 계정 경로 구성
    private static func configuredHomes(for configs: [AccountConfig]) -> [String: URL] {
        Dictionary(uniqueKeysWithValues: configs.compactMap { config in
            config.configuredHome.map { (config.id, $0) }
        })
    }

    /// 표시 계정이 없을 때 메뉴 막대의 앱 안내 아이콘 제공
    private func updateHiddenAccountsSettingsAccess(isHidden: Bool) {
        guard isHidden else {
            emptyAccountsPopover?.performClose(nil)
            emptyAccountsPopover = nil
            if let hiddenAccountsStatusItem {
                NSStatusBar.system.removeStatusItem(hiddenAccountsStatusItem)
                self.hiddenAccountsStatusItem = nil
            }
            return
        }
        if hiddenAccountsStatusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = AppBranding.menuBarIcon()
            item.button?.target = self
            item.button?.action = #selector(openEmptyAccountsInfo)
            item.button?.toolTip = "LLM Quota Checker"
            hiddenAccountsStatusItem = item
        }
        if let controller = emptyAccountsPopover?.contentViewController as? NSHostingController<EmptyAccountsView> {
            controller.rootView = makeEmptyAccountsView()
        }
    }

    /// 초기 등록 전 연결 가이드 또는 등록 완료 후 계정 상태 안내 표시
    @objc private func openEmptyAccountsInfo() {
        if preferences.requiresAccountSetup {
            openAccountSetupIfNeeded()
            return
        }
        guard let button = hiddenAccountsStatusItem?.button else { return }
        if emptyAccountsPopover?.isShown == true {
            emptyAccountsPopover?.performClose(nil)
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: makeEmptyAccountsView())
        popover.contentSize = EmptyAccountsView.contentSize
        emptyAccountsPopover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    /// 등록 상태별 설명과 설정 버튼의 공통 구성
    private func makeEmptyAccountsView() -> EmptyAccountsView {
        EmptyAccountsView(hasRegisteredAccounts: preferences.hasRegisteredAccounts, onConnectAccount: { [weak self] in
            self?.emptyAccountsPopover?.performClose(nil)
            self?.openAccountSetup()
        }) { [weak self] in
            self?.emptyAccountsPopover?.performClose(nil)
            self?.openSettings()
        }
    }
}
