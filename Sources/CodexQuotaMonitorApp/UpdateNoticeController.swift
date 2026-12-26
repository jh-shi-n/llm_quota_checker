import AppKit
import Combine
import QuotaFeatures
import QuotaInfrastructure

/// Keep the menu notice until a decision, including when macOS notifications are unavailable.
@MainActor
final class UpdateNoticeController: NSObject {
    private let store: AppUpdateStore
    private let notifications: QuotaResetNotificationService
    private let openUpdates: () -> Void
    private var subscription: AnyCancellable?
    var onNoticeChange: (() -> Void)?
    private var displayed: String?
    private var refreshTask: Task<Void, Never>?
    private var refreshPending = false

    init(store: AppUpdateStore, notifications: QuotaResetNotificationService, openUpdates: @escaping () -> Void) {
        self.store = store
        self.notifications = notifications
        self.openUpdates = openUpdates
        super.init()
        store.withdrawNotification = { [weak notifications] in notifications?.removeUpdate($0) }
    }

    func start() {
        guard subscription == nil else { return }
        notifications.onUpdateResponse = { [weak self] version, action in self?.respond(version, action) }
        subscription = store.$noticeVersion.combineLatest(
            notifications.delivery.$status.map(\.authorization).removeDuplicates()
        ).sink { [weak self] _, _ in
            self?.scheduleRefresh()
        }
    }

    func stop() {
        notifications.onUpdateResponse = nil
        subscription?.cancel()
        subscription = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshPending = false
    }

    private func scheduleRefresh() {
        refreshPending = true
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.refreshPending {
                self.refreshPending = false
                await self.refresh()
            }
            if !Task.isCancelled { self.refreshTask = nil }
        }
    }

    private func refresh() async {
        guard subscription != nil else { return }
        let version = store.noticeVersion
        if version != displayed {
            displayed = version
            onNoticeChange?()
        }
        let authorization = notifications.delivery.status.authorization
        let authorized = [.authorized, .provisional, .ephemeral].contains(authorization)
        await store.deliverNoticeIfNeeded(authorized: authorized) { [notifications] version in
            try Task.checkCancellation()
            try await notifications.sendUpdate(version)
        }
    }

    func respond(_ version: String, _ action: AppUpdateNoticeAction) {
        notifications.removeUpdate(version)
        if store.respond(to: version, action: action) { openUpdates() }
    }
}
