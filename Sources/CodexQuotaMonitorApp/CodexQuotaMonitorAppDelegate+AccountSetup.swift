import QuotaCore
import QuotaFeatures
import QuotaUI
@preconcurrency import AppKit
import SwiftUI

extension CodexQuotaMonitorAppDelegate: NSWindowDelegate {
    func openAccountSetupIfNeeded() {
        guard preferences.requiresAccountSetup else { return }
        openAccountSetup(start: .introduction)
    }

    /// The menu bar and Settings skip the introduction and reuse a visible guide.
    func openAccountSetup(start: AccountConnectionGuide.Page = .accounts) {
        if let accountSetupWindow {
            if start == .accounts { accountSetupModel?.showAccounts() }
            accountSetupWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let guide = AccountConnectionGuide(
            start: start, isRecovery: preferences.needsAccountRecovery, network: accountStore.networkState,
            registeredPaths: { [preferences] in preferences.accountPaths },
            checker: container.check,
            register: { [preferences] path, provider in
                guard let slot = preferences.registerAccount(path: path, provider: provider) else {
                    return .failed(preferences.accountPathError ?? preferences.persistenceError ?? "설정을 저장하지 못했습니다.\n다시 시도해 주세요.")
                }
                return .saved(slot)
            },
            didRegister: { [weak self] in
                guard let self, !self.terminating else { return }
                self.applySavedAccountPaths()
            }
        )
        let window = AccountSetupWindow.make(guide: guide) { [weak self] in self?.accountSetupWindow?.close() }
        window.delegate = self
        accountSetupModel = guide
        accountSetupWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === accountSetupWindow else { return }
        accountSetupModel?.close()
        accountSetupModel = nil
        accountSetupWindow = nil
        guard !terminating, !preferences.hasRegisteredAccounts else { return }
        Task { @MainActor [weak self] in
            guard let self, !self.terminating, self.accountSetupWindow == nil,
                  !self.preferences.hasRegisteredAccounts else { return }
            self.showEmptyAccountsInfo()
        }
    }
}
