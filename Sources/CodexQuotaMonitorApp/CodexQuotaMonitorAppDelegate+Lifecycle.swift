import QuotaCore
import QuotaInfrastructure
// 목적: 앱 시작·종료·절전 복귀 및 할당량 스냅샷 만료 정리
// 이용처: 앱 위임자의 macOS 수명주기 콜백
// 사용방법: NSApplicationDelegate 이벤트를 통한 자동 호출
@preconcurrency import AppKit

extension CodexQuotaMonitorAppDelegate {
    /// 앱 시작과 서비스 연결 및 진단·캐시 정리 시작
    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = notification
        DiagnosticLogContext.record(.appStarted, fields: [
            .version: .identifier(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"),
            .build: .identifier(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"),
        ])
        if let transaction = container.updateSettings {
            updateConfirmationTask = Task { await self.confirmUpdate(transaction) }
        } else {
            startMonitoring()
        }
    }

    /// Updaters from 0.6.5 onwards publish the launch outcome after observing our ready file.
    private func confirmUpdate(_ transaction: UpdateSettingsTransaction) async {
        do {
            try transaction.validate()
            try AppUpdateState.publishReadiness(settingsReady: !preferences.settingsLoadFailed && preferences.persistenceError == nil)
        } catch {
            AppOperationFailure(.updateReadiness, "업데이트 설정을 검증하지 못했습니다.", underlying: error).record()
            NSApp.terminate(nil)
            return
        }
        do {
            try await transaction.commitAfterInstallation(version: AppVersion.current)
            guard !terminating else { return }
            try preferences.completeUpdateMigration()
            startMonitoring()
        } catch {
            guard !terminating else { return }
            let failure = AppOperationFailure(.updateReadiness, "설정이 변경되었거나 설치 결과를 확인하지 못했습니다.", underlying: error)
            failure.record()
            AppErrorPresenter.present(title: "설정을 적용하지 못했습니다",
                                      message: "기존 설정을 확인한 뒤 앱을 다시 실행해 주세요.", failure: failure)
            NSApp.terminate(nil)
        }
    }

    private func startMonitoring() {
        observeAccountStates()
        appUpdates.startAutomaticChecks()
        DiagnosticLogContext.recordCLIVersion()
        installWakeObserver()
        quotaResetNotifications.start()
        updateNotices.start()
        lifecycleCoordinator.launch()
        if preferences.hasPendingConnections { settingsNavigation.selectedTab = .accounts }
        if preferences.persistenceError != nil || preferences.hasPendingConnections { openSettings() }
        else { openAccountSetupIfNeeded() }
        Task { await sessionActivityMonitor.start() }
        quotaSnapshotCleanupTask = Task { [preferences] in
            while !Task.isCancelled {
                preferences.cleanupQuotaSnapshots()
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
            }
        }
        synchronizeLaunchAtLoginStatus()
        quotaResetNotifications.refreshAuthorization()
        appUpdates.observeInstallationFailure()
    }

    /// 시스템 설정에서 앱으로 복귀할 때 자동실행 승인 상태 재확인
    func applicationDidBecomeActive(_ notification: Notification) {
        _ = notification
        guard container.updateSettings?.isStagingUpdate != true else { return }
        synchronizeLaunchAtLoginStatus()
    }

    /// 종료 응답을 지연해 비동기 조회 취소와 native 자식 정리에 최대 2초 제공
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        stopBackgroundWork()
        let reply = AppTerminationReplyGate(sender)
        Task {
            async let claude: Void = container.claude.query.cancelAll()
            async let queries: Void = accountStore.shutdown(timeout: 2)
            async let processes: Void = ProcessGroupTermination.shutdown()
            async let sessions: Void = sessionActivityMonitor.stop()
            await preferences.waitForCacheIO()
            await preferences.services.tokens.waitForPersistence()
            await preferences.services.probes.waitForPersistence()
            _ = await (claude, queries, processes, sessions)
            reply.finish()
        }
        Task {
            try? await Task.sleep(for: .seconds(3))
            await ProcessGroupTermination.shutdown()
            reply.finish()
        }
        return .terminateLater
    }

    private func stopBackgroundWork() {
        guard !terminating else { return }
        terminating = true
        updateConfirmationTask?.cancel()
        updateConfirmationTask = nil
        statesCancellable?.cancel()
        statesCancellable = nil
        quotaMonitoring.stop()
        sessionActivityDelivery.stop()
        resetTime.stop()
        for task in container.activeProbes.values { task.cancel() }
        container.activeProbes.removeAll()
        preferences.services.probes.cancelAll()
        preferences.services.tokens.invalidateAll()
        for store in preferences.services.statuses.values { store.cancel() }
        serviceMenuTask?.cancel()
        serviceMenuTask = nil
        updateNotices.stop()
        appUpdates.cancel()
        accountSetupModel?.close()
        quotaSnapshotCleanupTask?.cancel()
        quotaSnapshotCleanupTask = nil
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DiagnosticLogContext.record(.appTerminating)
        stopBackgroundWork()
        servicePopover?.performClose(nil)
        servicePopover = nil
        if let serviceStatusItem {
            NSStatusBar.system.removeStatusItem(serviceStatusItem)
            self.serviceStatusItem = nil
        }
        activityToastCancellable?.cancel()
        activityToastCancellable = nil
        Task { await sessionActivityMonitor.stop() }
        lifecycleCoordinator.terminate()
        accountSetupWindow?.close()
        DiagnosticLogger.shared.flush(timeout: 1)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        _ = sender
        return false
    }

    private func installWakeObserver() {
        guard wakeObserver == nil else { return }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetTime.prepareForSleep() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.terminating else { return }
                self.appUpdates.check(force: false)
                DiagnosticLogContext.record(.appWoke)
                DiagnosticLogger.shared.maintain()
                self.preferences.cleanupQuotaSnapshots()
                await self.lifecycleCoordinator.wake(startupInProgress: self.quotaMonitoring.isStarting == true)
                if self.quotaMonitoring.isStarting == false {
                    await self.resetTime.tick()
                }
            }
        }
    }
}

/// 정상 정리와 종료 제한시간 경쟁에서 AppKit 종료 응답의 단일 전달
@MainActor
private final class AppTerminationReplyGate {
    private let application: NSApplication
    private var finished = false

    /// 종료 요청 대상 앱 보관
    init(_ application: NSApplication) { self.application = application }

    /// 먼저 완료된 종료 경로에서만 응답 전달
    func finish() {
        guard !finished else { return }
        finished = true
        application.reply(toApplicationShouldTerminate: true)
    }
}
