import Foundation
import QuotaCore
import QuotaFeatures

/// v3 keeps stable slot numbers for existing UI bindings. Array order is display order.
struct SettingsRecord: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var index: Int
        var connection: Connection?
        // Preserve display preferences on empty slots during migration.
        var emptyName: String?
        var emptyVisible: Bool?
    }

    let schemaVersion: Int
    let hasRegisteredAccount: Bool
    let firstAccountRegisteredAt: Date?
    let accountPathsWereRemoved: Bool
    let slots: [Entry]
    let refreshIntervalMinutes: Int
    let resetReminderMinutes: Int
    let activityNotificationDurationSeconds: Int
    let showAccountLabels: Bool
    let launchAtLogin: Bool
    let tokenUsageOptions: TokenUsageOptions?
    let automaticResetPingEnabled: Bool?
    let automaticRefreshEnabled: Bool?
    let notchDisplayStyle: String?
    let pingModel: PingModelSelection?

    @MainActor init(settings: AppPreferencesPayload, history: InstallationHistory, removed: Bool, slots: [Slot]) {
        schemaVersion = 3
        hasRegisteredAccount = history.hasRegisteredAccount
        firstAccountRegisteredAt = history.firstAccountRegisteredAt
        accountPathsWereRemoved = removed
        self.slots = settings.accountDisplayOrder.compactMap { id in
            guard let slot = slots.first(where: { "C\($0.index)" == id }) else { return nil }
            return Entry(index: slot.index, connection: slot.connection,
                         emptyName: slot.connection == nil ? settings.accountDisplayNames?[id] : nil,
                         emptyVisible: slot.connection == nil ? settings.enabledAccountIDs.contains(id) : nil)
        }
        refreshIntervalMinutes = settings.refreshIntervalMinutes
        resetReminderMinutes = settings.resetReminderMinutes
        activityNotificationDurationSeconds = settings.activityNotificationDurationSeconds
        showAccountLabels = settings.showAccountLabels
        launchAtLogin = settings.launchAtLogin
        tokenUsageOptions = settings.tokenUsageOptions
        automaticResetPingEnabled = settings.automaticResetPingEnabled
        automaticRefreshEnabled = settings.automaticRefreshEnabled
        notchDisplayStyle = settings.notchDisplayStyle
        pingModel = settings.pingModel
    }

    func document() throws -> AppConfigurationDocument {
        let ordered = slots.sorted { $0.index < $1.index }
        let connections = slots.compactMap(\.connection)
        guard schemaVersion == 3, ordered.map(\.index) == Array(1...SlotLayout.capacity),
              Set(connections.map(\.id)).count == connections.count,
              connections.allSatisfy({ $0.folderPath.hasPrefix("/") && $0.provider.descriptor != nil }),
              hasRegisteredAccount || (connections.isEmpty && firstAccountRegisteredAt == nil),
              !accountPathsWereRemoved || (hasRegisteredAccount && connections.isEmpty)
        else { throw CocoaError(.fileReadCorruptFile) }
        var names = [String: String]()
        for slot in ordered { names["C\(slot.index)"] = slot.connection?.displayName ?? slot.emptyName }
        let payload = AppPreferencesPayload(
            accountPaths: ordered.map { $0.connection?.folderPath ?? "" },
            enabledAccountIDs: ordered.filter { $0.connection?.isVisible ?? $0.emptyVisible ?? true }.map { "C\($0.index)" },
            accountDisplayOrder: slots.map { "C\($0.index)" }, refreshIntervalMinutes: refreshIntervalMinutes,
            resetReminderMinutes: resetReminderMinutes, activityNotificationDurationSeconds: activityNotificationDurationSeconds,
            showAccountLabels: showAccountLabels, launchAtLogin: launchAtLogin, accountDisplayNames: names,
            tokenUsageOptions: tokenUsageOptions, automaticResetPingEnabled: automaticResetPingEnabled,
            automaticRefreshEnabled: automaticRefreshEnabled, notchDisplayStyle: notchDisplayStyle, pingModel: pingModel)
        return AppConfigurationDocument(schemaVersion: 3,
            installation: InstallationHistory(hasRegisteredAccount: hasRegisteredAccount, firstAccountRegisteredAt: firstAccountRegisteredAt),
            settings: payload, slots: ordered.map { Slot(index: $0.index, connection: $0.connection) },
            accountPathsWereRemoved: accountPathsWereRemoved)
    }
}

enum SettingsMigrator {
    static func slots(for settings: AppPreferencesPayload, previous: [Slot],
                      choices: [String: AccountProvider] = [:]) -> [Slot] {
        settings.accountPaths.enumerated().map { index, path in
            let id = "C\(index + 1)"
            guard !path.isEmpty else { return Slot(index: index + 1) }
            let old = previous.first { $0.index == index + 1 }?.connection
            var connection: Connection
            if let old, old.folderPath == path {
                connection = old
            } else {
                let provider = choices[path] ?? AccountProvider.detect(home: URL(fileURLWithPath: path))
                connection = Connection(folderPath: path, provider: provider)
            }
            connection.displayName = settings.accountDisplayNames?[id]
            connection.isVisible = settings.enabledAccountIDs.contains(id)
            return Slot(index: index + 1, connection: connection)
        }
    }
}
