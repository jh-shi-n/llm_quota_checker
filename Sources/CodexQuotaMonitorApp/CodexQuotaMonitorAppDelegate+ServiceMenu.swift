import QuotaCore
import QuotaInfrastructure
import QuotaFeatures
import QuotaUI
@preconcurrency import AppKit
import SwiftUI

extension CodexQuotaMonitorAppDelegate: NSPopoverDelegate {
    func installServiceMenuIfNeeded() {
        if serviceStatusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = AppBranding.menuBarIcon()
                ?? NSImage(systemSymbolName: "gauge", accessibilityDescription: "LLM Quota Checker")
            item.button?.sendAction(on: .leftMouseDown)
            item.button?.target = self
            item.button?.action = #selector(toggleServiceMenu)
            serviceStatusItem = item
        }
        guard let item = serviceStatusItem else { return }
        defer { item.button?.setAccessibilityLabel(item.button?.toolTip) }
        if let version = appUpdates.noticeVersion {
            item.length = NSStatusItem.variableLength
            item.button?.imagePosition = .imageLeading
            item.button?.title = "•"
            item.button?.toolTip = "LLM Quota Checker \(version) 업데이트"
            return
        }
        item.length = NSStatusItem.squareLength
        item.button?.title = ""
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = preferences.hasRegisteredAccounts
            ? "LLM Quota Checker · 연결한 서비스" : EmptyAccountsPresentation.connectMessage
    }

    @objc private func toggleServiceMenu() {
        // Transient popovers may close before the status button receives the same mouse-down.
        if let event = NSApp.currentEvent, event.type == .leftMouseDown,
           serviceMenuDismissal == event.timestamp { return }
        if let popover = servicePopover {
            if popover.isShown { popover.performClose(nil) }
            else { clearServiceMenu(popover) }
        } else {
            showServiceMenu()
        }
    }

    func showServiceMenu() {
        installServiceMenuIfNeeded()
        guard let button = serviceStatusItem?.button, servicePopover == nil else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        servicePopover = popover
        // Read the monitor's last poll before sizing. Opening the menu never contacts a provider.
        serviceMenuTask = Task { @MainActor [weak self, weak popover, weak button] in
            var previous: ServiceMenuState?
            var previousNotice: String?
            while !Task.isCancelled {
                guard let self, let popover, let button, self.servicePopover === popover else { return }
                let configs = self.preferences.monitoredAccounts
                let snapshots = await self.sessionActivityMonitor.menuSnapshots(matching: configs)
                guard !Task.isCancelled, self.servicePopover === popover else { return }
                guard self.preferences.monitoredAccounts == configs else { continue }
                let now = Date()
                let state = self.serviceMenuState(snapshots: snapshots, now: now)
                if state != previous || self.appUpdates.noticeVersion != previousNotice {
                    previousNotice = self.appUpdates.noticeVersion
                    self.populate(popover, with: state)
                    if previous == nil {
                        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                        guard popover.isShown else { return self.clearServiceMenu(popover) }
                    }
                    previous = state
                }
                let nextExpiry = snapshots.values.flatMap(\.sessions).compactMap(\.expiresAt)
                    .filter { $0 > now }.min()
                let delay = min(2, max(0, nextExpiry?.timeIntervalSinceNow ?? 2))
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func popoverWillClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, servicePopover === popover,
              let event = NSApp.currentEvent, event.type == .leftMouseDown else { return }
        serviceMenuDismissal = event.timestamp
    }

    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover else { return }
        clearServiceMenu(popover)
    }

    private func clearServiceMenu(_ popover: NSPopover) {
        guard servicePopover === popover else { return }
        serviceMenuTask?.cancel()
        serviceMenuTask = nil
        servicePopover = nil
    }

    private func serviceMenuState(snapshots: [String: SessionActivitySnapshot], now: Date) -> ServiceMenuState {
        ServiceMenuState(slots: preferences.slots, displayOrder: preferences.accountDisplayOrder,
                         states: accountStore.states, snapshots: snapshots, now: now,
                         pingEnabled: preferences.automaticPingEnabled(for:))
    }

    private func populate(_ popover: NSPopover, with state: ServiceMenuState) {
        let connect: () -> Void = { [weak self] in
            self?.servicePopover?.performClose(nil)
            self?.openAccountSetup()
        }
        let settings: () -> Void = { [weak self] in
            self?.servicePopover?.performClose(nil)
            self?.settingsNavigation.selectedTab = .accounts
            self?.openSettings()
        }
        let view: AnyView
        if state.sections.isEmpty {
            view = AnyView(EmptyAccountsView(hasRegisteredAccounts: state.hasAccounts,
                                             needsConfirmation: state.needsConfirmation,
                                             onConnectAccount: connect, onOpenSettings: settings))
        } else {
            view = AnyView(ConnectedServicesView(sections: state.sections, canAdd: state.canAdd,
                                                needsConfirmation: state.needsConfirmation,
                                                onConnect: connect, onSettings: settings))
        }
        let content = AnyView(serviceMenuContent(view))
        let host: NSHostingController<AnyView>
        if let current = popover.contentViewController as? NSHostingController<AnyView> {
            current.rootView = content
            host = current
        } else {
            host = NSHostingController(rootView: content)
            popover.contentViewController = host
        }
        let size = host.view.fittingSize
        popover.contentSize = state.sections.isEmpty && appUpdates.noticeVersion == nil ? EmptyAccountsView.contentSize : size
    }

    @ViewBuilder
    private func serviceMenuContent(_ view: AnyView) -> some View {
        if let version = appUpdates.noticeVersion {
            VStack(spacing: 0) {
                ServiceMenuNotice(version: version) { [weak self] action in
                    self?.servicePopover?.performClose(nil)
                    self?.updateNotices.respond(version, action)
                }
                Divider()
                view
            }
            .frame(width: 340)
        } else {
            view
        }
    }
}
