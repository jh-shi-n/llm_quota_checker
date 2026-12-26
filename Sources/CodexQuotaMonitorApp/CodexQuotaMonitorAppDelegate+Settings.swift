import QuotaCore
import QuotaInfrastructure
import ProviderClaude
import QuotaFeatures
import QuotaUI
// 목적: 설정 화면 바인딩과 앱 위임자 설정 변경 처리
@preconcurrency import AppKit
import SwiftUI


extension CodexQuotaMonitorAppDelegate {
    func openSettings() {
        appUpdates.check(force: false)
        synchronizeLaunchAtLoginStatus()
        quotaResetNotifications.refreshAuthorization()
        // Accessory apps can report `showSettingsWindow:` as handled without
        // actually presenting SwiftUI's Settings scene. Ring clicks therefore
        // use the concrete AppKit host directly and reuse it on later clicks.
        if let window = SettingsWindowPresentation.existing(system: systemSettingsWindow, fallback: fallbackSettingsWindow) {
            SettingsWindowPresentation.show(window)
        } else {
            createFallbackSettingsWindow()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 한글 제목과 공통 콘텐츠 크기의 설정 창 생성
    private func createFallbackSettingsWindow() {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsView.defaultWindowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "LLM Quota Checker 설정"
        window.isReleasedWhenClosed = false
        window.contentMinSize = SettingsView.minimumWindowSize
        window.contentViewController = NSHostingController(rootView: makeSettingsView())
        window.center()
        fallbackSettingsWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    /// 목적: 설정 화면과 앱 위임자 저장·렌더 콜백 연결
    func makeSettingsView() -> some View {
        SettingsPreferencesHost(preferences: preferences) {
            [weak self, catalog = container.modelCatalog, launchAtLoginService, delivery = quotaResetNotifications.delivery, appUpdates, settingsNavigation] store in
            SettingsView(
                connectionPreferences: store,
                onConfirmLegacy: { [weak self] index in
                    guard let self else { return }
                    self.applyAccountPaths(self.preferences.accountPaths, confirm: index)
                },
                loadCatalog: { await catalog.load($0, connections: $1, request: $2) },
                refreshIntervalMinutes: Binding(
                    get: { [weak self] in self?.preferences.refreshIntervalMinutes ?? 5 },
                    set: { [weak self] value in self?.applyRefreshInterval(value) }
                ),
                accountPaths: Binding(
                    get: { [weak self] in self?.preferences.accountPaths ?? [] },
                    set: { [weak self] values in self?.applyAccountPaths(values) }
                ),
                launchAtLogin: Binding(
                    get: { [weak self] in self?.launchAtLoginService.currentStatus == .enabled },
                    set: { [weak self] enabled in self?.applyLaunchAtLogin(enabled) }
                ),
                launchAtLoginService: launchAtLoginService,
                notchDisplayStyle: Binding(
                    get: { store.notchDisplayStyle },
                    set: { [weak self] style in
                        guard let self else { return }
                        self.preferences.updateNotchDisplayStyle(style)
                        self.render(states: self.accountStore.states)
                    }
                ),
                showAccountLabels: Binding(
                    get: { [weak self] in self?.preferences.showAccountLabels ?? false },
                    set: { [weak self] enabled in self?.applyShowAccountLabels(enabled) }
                ),
                activityNotificationDurationSeconds: Binding(
                    get: { [weak self] in
                        self?.preferences.activityNotificationDurationSeconds
                            ?? PreferencesStore.defaultActivityNotificationDurationSeconds
                    },
                    set: { [weak self] seconds in
                        self?.applyActivityNotificationDuration(seconds)
                    }
                ),
                enabledAccountIDs: Binding(
                    get: { [weak self] in
                        self?.preferences.enabledAccountIDs ?? PreferencesStore.defaultEnabledAccountIDs
                    },
                    set: { [weak self] ids in self?.applyEnabledAccountIDs(ids) }
                ),
                accountDisplayOrder: Binding(
                    get: { [weak self] in
                        self?.preferences.accountDisplayOrder ?? PreferencesStore.defaultAccountDisplayOrder
                    },
                    set: { [weak self] ids in self?.applyAccountDisplayOrder(ids) }
                ),
                accountDisplayNames: Binding(
                    get: { [weak self] in self?.preferences.accountDisplayNames ?? [:] },
                    set: { [weak self] names in
                        guard let self else { return }
                        self.preferences.updateAccountDisplayNames(names)
                        self.render(states: self.accountStore.states)
                    }
                ),
                automaticRefreshEnabled: Binding(
                    get: { [weak self] in self?.preferences.automaticRefreshEnabled ?? true },
                    set: { [weak self] value in self?.preferences.updateAutomaticRefresh(value) }
                ),
                resetReminderMinutes: Binding(
                    get: { [weak self] in self?.preferences.resetReminderMinutes ?? 5 },
                    set: { [weak self] minutes in
                        guard let self else { return }
                        guard self.preferences.updateResetReminder(minutes: minutes) else { return }
                        self.reconcileResets(self.accountStore.states)
                        if self.preferences.resetReminderMinutes > 0 && self.quotaResetNotifications.delivery.status.authorization == .notRequested {
                            self.quotaResetNotifications.retryAuthorization()
                        }
                    }
                ),
                notificationDelivery: delivery,
                onRetryNotificationAuthorization: { [weak self] in
                    self?.quotaResetNotifications.retryAuthorization()
                },
                onSendNotificationTest: { [weak self] in
                    self?.quotaResetNotifications.sendTestNotification()
                },
                onOpenNotificationSettings: { [weak self] in
                    self?.openNotificationSettings()
                },
                tokenUsageOptions: Binding(
                    get: { [weak self] in self?.preferences.tokenUsageOptions ?? TokenUsageOptions() },
                    set: { [weak self] in self?.applyTokenUsageOptions($0) }
                ),
                onConnectAccount: { [weak self] in self?.openAccountSetup() },
                appUpdateStore: AnyView(AppUpdateSettingsSection(store: appUpdates)),
                navigation: settingsNavigation,
                canClean: { LegacyCleanup(home: $0) != nil },
                clean: { [weak self] home in self?.cleanLegacyFiles(home: home) }
            )
            .safeAreaInset(edge: .top) { StorageStatusView(preferences: store) }
        }
    }

    /// 사용자 동작 시 macOS 알림 시스템 설정 열기
    private func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func applyRefreshInterval(_ minutes: Int) {
        let preferences = self.preferences
        lifecycleCoordinator.applyRefreshInterval(minutes: minutes) { value in
            preferences.updateRefreshInterval(minutes: value)
            return preferences.refreshIntervalMinutes
        }
    }

    /// 설정 화면의 경로 저장 후 서비스·표시 갱신 시작
    func applyAccountPaths(_ paths: [String], confirm: Int? = nil) {
        let previous = preferences.slots
        if let message = preferences.duplicatePathError(paths) {
            AppErrorPresenter.present(title: "계정 경로를 확인해 주세요", message: message)
            return
        }
        var choices = [String: AccountProvider]()
        for (index, value) in paths.enumerated() where preferences.accountPaths.indices.contains(index) {
            let path = preferences.normalizedAccountPath(value)
            let pending = index == confirm && previous[index].pendingPath == path
            guard !path.isEmpty, pending || path != preferences.accountPaths[index] else { continue }
            guard preferences.validateAccountPath(path) == .valid else {
                AppErrorPresenter.present(title: "계정 경로를 확인해 주세요", message: "폴더가 없거나 접근할 수 없습니다.")
                return
            }
            let matches = ProviderRegistry.detect(URL(fileURLWithPath: path))
            if pending && matches.isEmpty {
                AppErrorPresenter.present(title: "서비스를 확인하지 못했습니다",
                                          message: "폴더 접근 권한과 로그인 상태를 확인하거나 다른 폴더를 선택해 주세요.")
                return
            }
            guard pending || matches.count > 1 else { continue }
            let alert = NSAlert()
            alert.messageText = "연결할 서비스를 선택해 주세요"
            alert.informativeText = path
            alert.addButton(withTitle: "취소")
            for provider in matches { alert.addButton(withTitle: provider.displayName) }
            let choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertSecondButtonReturn.rawValue
            guard matches.indices.contains(choice) else { return }
            choices[path] = matches[choice]
        }
        guard previous == preferences.slots else {
            AppErrorPresenter.present(title: "계정 정보가 변경되었습니다", message: "현재 경로를 확인하고 다시 적용해 주세요.")
            return
        }
        let accepted = paths.contains(where: { !$0.isEmpty })
            ? preferences.registerAccountPaths(paths, choices: choices) : preferences.updateAccountPaths(paths)
        guard accepted else {
            AppErrorPresenter.present(title: "설정을 반영하지 못했습니다",
                                      message: preferences.accountPathError ?? preferences.persistenceError ?? AppErrorCode.settingsWrite.message("계정 경로를 확인한 뒤 다시 시도해 주세요."))
            return
        }
        applySavedAccountPaths()
    }

    /// 저장된 경로의 서비스 재구성·화면 반영. 연결 결과 창은 사용자가 닫을 때까지 유지
    func applySavedAccountPaths() {
        let paths = preferences.accountPaths
        Task { @MainActor [weak self] in
            guard let self, self.preferences.accountPaths == paths else { return }
            await self.lifecycleCoordinator.reconfigure(paths: paths)
            guard self.preferences.accountPaths == paths else { return }
            self.render(states: self.accountStore.states)
            if !self.preferences.hasRegisteredAccounts { self.openAccountSetupIfNeeded() }
        }
    }

    /// 계정 토큰 그래프의 형태·표시 범위 저장
    private func applyTokenUsageOptions(_ options: TokenUsageOptions) {
        preferences.updateTokenUsageOptions(options)
    }

    /// 시스템의 실제 활성 여부만 설정에 반영; 등록 변경과 반복 저장 제외
    func synchronizeLaunchAtLoginStatus() {
        let status = launchAtLoginService.refreshStatus()
        let enabled = status == .enabled
        if preferences.launchAtLogin != enabled { preferences.updateLaunchAtLogin(enabled) }
    }

    /// 사용자 토글 요청 처리 후 실제 상태 저장과 승인·실패 안내
    private func applyLaunchAtLogin(_ enabled: Bool) {
        switch launchAtLoginService.setEnabled(enabled) {
        case let .success(status):
            synchronizeLaunchAtLoginStatus()
            let effective = enabled ? status == .enabled : status == .disabled || status == .notFound
            if !effective {
                presentLaunchAtLoginStatus(status, requestedEnabled: enabled)
            }
        case let .failure(error):
            synchronizeLaunchAtLoginStatus()
            presentLaunchAtLoginFailureMessage(error.localizedDescription)
        }
    }

    private func applyShowAccountLabels(_ enabled: Bool) {
        preferences.updateShowAccountLabels(enabled)
        render(states: accountStore.states)
    }

    /// 목적: 활성 계정 설정 저장 후 현재 상태 재렌더
    private func applyEnabledAccountIDs(_ ids: [String]) {
        preferences.updateEnabledAccountIDs(ids)
        Task { await sessionActivityMonitor.reconfigure(accounts: preferences.monitoredAccounts) }
        render(states: accountStore.states)
    }

    /// 목적: 계정 표시 순서 저장 후 현재 상태 재렌더
    private func applyAccountDisplayOrder(_ ids: [String]) {
        preferences.updateAccountDisplayOrder(ids)
        render(states: accountStore.states)
    }

    private func applyActivityNotificationDuration(_ seconds: Int) {
        preferences.updateActivityNotificationDuration(seconds: seconds)
        sessionActivityToastQueue.updateDuration(
            seconds: preferences.activityNotificationDurationSeconds
        )
    }

    private func presentLaunchAtLoginStatus(_ status: LaunchAtLoginStatus, requestedEnabled: Bool) {
        let message: String
        switch status {
        case .requiresApproval:
            presentLaunchAtLoginApproval()
            return
        case .notFound:
            message = "macOS에서 설치된 앱을 찾을 수 없습니다."
        case .disabled:
            message = requestedEnabled
                ? "로그인 시 자동 실행이 활성화되지 않았습니다."
                : "로그인 시 자동 실행이 꺼져 있습니다."
        case .enabled:
            message = "로그인 시 자동 실행이 켜져 있습니다."
        }
        presentLaunchAtLoginFailureMessage(message)
    }

    private func presentLaunchAtLoginApproval() {
        let alert = NSAlert()
        alert.messageText = "로그인 시 자동 실행 승인"
        alert.informativeText = "앱이 등록되었습니다.\n시스템 설정에서 ‘로그인 항목’을 여세요.\n앱의 자동 실행을 승인하세요."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "로그인 항목 열기")
        alert.addButton(withTitle: "취소")

        if let settingsWindow = settingsHostWindow {
            alert.beginSheetModal(for: settingsWindow) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.launchAtLoginService.openSystemSettingsLoginItems()
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            launchAtLoginService.openSystemSettingsLoginItems()
        }
    }

    /// 로그인 항목 실패 코드와 해당 오류 정보 복사 대화상자 표시
    private func presentLaunchAtLoginFailureMessage(_ message: String) {
        let failure = AppOperationFailure(.loginItem, "로그인 시 자동 실행을 변경하지 못했습니다.")
        failure.record()
        AppErrorPresenter.present(title: "로그인 시 자동 실행을 변경하지 못했습니다",
                                  message: AppErrorCode.loginItem.message(message), failure: failure)
    }

    private var settingsHostWindow: NSWindow? {
        if let fallbackSettingsWindow, fallbackSettingsWindow.isVisible {
            return fallbackSettingsWindow
        }
        if let keyWindow = NSApp.keyWindow, keyWindow.isVisible {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow, mainWindow.isVisible {
            return mainWindow
        }
        return nil
    }
}

/// 설정과 캐시 오류를 구분하고 복구 원본 위치를 안내하는 설정 화면 영역
private struct StorageStatusView: View {
    @ObservedObject var preferences: PreferencesStore

    var body: some View {
        if preferences.persistenceError != nil || preferences.cacheError != nil || preferences.tokenHistoryError != nil || preferences.hasPendingConnections {
            VStack(alignment: .leading, spacing: 6) {
                if preferences.hasPendingConnections {
                    Text("이전 계정 폴더가 있습니다.\n계정 탭에서 서비스를 확인하세요.").foregroundStyle(.orange)
                }
                if let error = preferences.persistenceError {
                    Text(error).foregroundStyle(.red)
                    if preferences.settingsLoadFailed {
                        Text("원본 설정을 보존했습니다.\n손상된 설정을 복구하세요.\n앱을 다시 실행하세요.")
                    }
                }
                if let error = preferences.cacheError {
                    Text(error).foregroundStyle(.orange)
                    Button(preferences.cacheRetryTitle) {
                        preferences.retryCacheOperation()
                    }
                    .buttonStyle(.appAction)
                    .disabled(preferences.restoringCache || preferences.retryingCache)
                }
                if let error = preferences.tokenHistoryError {
                    Text(error).foregroundStyle(.orange)
                }
                Button("설정 저장 위치 열기") {
                    NSWorkspace.shared.open(AppConfigurationFile.defaultFileURL.deletingLastPathComponent())
                }
                .buttonStyle(.appAction)
            }
            .font(.caption)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension CodexQuotaMonitorAppDelegate {
    /// 사용자가 확인한 연결만 해제하고 원본을 별도로 보관한다.
    private func cleanLegacyFiles(home: URL) {
        let original = preferences.slots
        guard preferences.accountConfigs.contains(where: {
            $0.isConfigured && $0.provider.capabilities.legacyCleanup && $0.home == home
        }) else { return }
        let alert = NSAlert()
        guard let cleanup = LegacyCleanup(home: home) else {
            alert.messageText = "정리할 수 있는 이전 버전 파일이 없습니다."
            alert.runModal()
            return
        }
        alert.messageText = "이전 버전 파일을 정리할까요?"
        alert.informativeText = ([home.path, "이전 앱이 설정한 항목만 복원합니다.\n한도, 세션, 통계 파일은 그대로 둡니다."]
            + cleanup.affectedFiles + ["원본 백업", cleanup.backupURL.path]).joined(separator: "\n")
        alert.addButton(withTitle: "취소")
        alert.addButton(withTitle: "정리")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            guard preferences.slots == original else {
                AppErrorPresenter.present(title: "계정 정보가 변경되었습니다", message: "계정 폴더를 확인한 뒤 다시 시도하세요.")
                return
            }
            try cleanup.apply(approved: true)
        }
        catch {
            var message = "사용 중이거나 변경된 파일을 확인한 뒤 다시 시도하세요."
            if FileManager.default.fileExists(atPath: cleanup.backupURL.path) {
                message += "\n자동 복원이 끝나지 않았습니다.\n원본 백업을 확인하세요.\n\(cleanup.backupURL.path)"
            }
            AppErrorPresenter.present(title: "정리를 완료하지 못했습니다", message: message)
        }
    }

}
