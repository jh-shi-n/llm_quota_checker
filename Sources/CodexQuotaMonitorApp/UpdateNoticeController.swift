import AppKit
import Combine
import QuotaFeatures
import QuotaInfrastructure

/// Keep a menu item until a decision, including when macOS notifications are unavailable.
@MainActor
final class UpdateNoticeController: NSObject {
    private let store: AppUpdateStore
    private let notifications: QuotaResetNotificationService
    private let openUpdates: () -> Void
    private var subscription: AnyCancellable?
    private var item: NSStatusItem?
    private var displayed: String?

    init(store: AppUpdateStore, notifications: QuotaResetNotificationService, openUpdates: @escaping () -> Void) {
        self.store = store
        self.notifications = notifications
        self.openUpdates = openUpdates
        super.init()
        store.withdrawNotification = { [weak notifications] in notifications?.removeUpdate($0) }
        notifications.onUpdateResponse = { [weak self] version, action in self?.respond(version, action) }
    }

    func start() {
        guard subscription == nil else { return }
        subscription = store.$noticeVersion.combineLatest(
            notifications.delivery.$status.map(\.authorization).removeDuplicates()
        ).sink { [weak self] _, _ in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
    }

    func stop() {
        notifications.onUpdateResponse = nil
        subscription?.cancel()
        subscription = nil
        removeItem()
    }

    private func refresh() async {
        guard subscription != nil else { return }
        let version = store.noticeVersion
        if version != displayed {
            removeItem()
            if let version { showItem(version) }
        }
        let authorization = notifications.delivery.status.authorization
        let authorized = [.authorized, .provisional, .ephemeral].contains(authorization)
        await store.deliverNoticeIfNeeded(authorized: authorized) { [notifications] version in
            try await notifications.sendUpdate(version)
        }
    }

    private func removeItem() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        displayed = nil
    }

    private func showItem(_ version: String) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let label = "LLM Quota Checker \(version) 업데이트"
        item.button?.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: label)
        item.button?.toolTip = label
        let menu = NSMenu()
        menu.addItem(withTitle: label, action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        for action in AppUpdateNoticeAction.allCases {
            let entry = menu.addItem(withTitle: action.title, action: #selector(selectAction(_:)), keyEquivalent: "")
            entry.identifier = .init(action.rawValue)
            entry.representedObject = version
            entry.target = self
        }
        item.menu = menu
        self.item = item
        displayed = version
    }

    @objc private func selectAction(_ sender: NSMenuItem) {
        guard let version = sender.representedObject as? String, let id = sender.identifier,
              let action = AppUpdateNoticeAction(rawValue: id.rawValue) else { return }
        respond(version, action)
    }

    private func respond(_ version: String, _ action: AppUpdateNoticeAction) {
        notifications.removeUpdate(version)
        if store.respond(to: version, action: action) { openUpdates() }
    }
}
