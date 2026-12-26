import QuotaCore
import Foundation

/// v3 keeps stable slot numbers for existing UI bindings. Array order is display order.
struct SettingsRecord: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var index: Int
        var connection: Connection?
        var pendingPath: String?
        // Preserve display preferences on empty slots during migration.
        var emptyName: String?
        var emptyVisible: Bool?
        var quotaDecimalPlaces: Int?
    }

    let schemaVersion: Int
    let hasRegisteredAccount: Bool
    let firstAccountRegisteredAt: Date?
    let accountPathsWereRemoved: Bool
    let slots: [Entry]
    let refreshIntervalMinutes: Int
    let resetReminderMinutes: Int
    let activityNotificationDurationSeconds: Int
    let linkedSessions: Bool?
    let showAccountLabels: Bool
    let launchAtLogin: Bool
    let tokenUsageOptions: TokenUsageOptions?
    let automaticResetPingEnabled: Bool?
    let automaticPingProviders: [String]?
    let fixedModels: [String: FixedPingModel]?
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
            return Entry(index: slot.index, connection: slot.connection, pendingPath: slot.pendingPath,
                         emptyName: slot.connection == nil ? settings.accountDisplayNames?[id] : nil,
                         emptyVisible: slot.connection == nil ? settings.enabledAccountIDs.contains(id) : nil,
                         quotaDecimalPlaces: settings.quotaDecimalPlaces?[id] ?? 0)
        }
        refreshIntervalMinutes = settings.refreshIntervalMinutes
        resetReminderMinutes = settings.resetReminderMinutes
        activityNotificationDurationSeconds = settings.activityNotificationDurationSeconds
        linkedSessions = settings.linkedSessions
        showAccountLabels = settings.showAccountLabels
        launchAtLogin = settings.launchAtLogin
        tokenUsageOptions = settings.tokenUsageOptions
        automaticResetPingEnabled = settings.automaticResetPingEnabled
        // 0.8.3 cannot select fixed Gemini models. Never let it send with an unintended automatic model.
        fixedModels = settings.fixedModels
        let compatible = settings.automaticPingProviders?.filter { settings.fixedModels?[$0] == nil }
        automaticPingProviders = compatible?.isEmpty == true ? nil : compatible
        automaticRefreshEnabled = settings.automaticRefreshEnabled
        notchDisplayStyle = settings.notchDisplayStyle
        pingModel = settings.pingModel
    }

    // Keep decoding the flat v3 preview written by early 0.7 builds.
    private struct Grouped: Codable {
        struct Refresh: Codable { let automatic: Bool?; let intervalMinutes: Int }
        struct Reset: Codable {
            let reminderMinutes: Int
            let autoPing: Bool?
            let pingModel: PingModelSelection?
            let automaticPingProviders: [String]?
            let fixedModels: [String: FixedPingModel]?
        }
        struct Display: Codable {
            let notchStyle: String?
            let linkedSessions: Bool?
            let showNames: Bool
            let tokenChart: String?
            let tokenRangeMonths: Int?
            let weeklyStyle: TokenChartStyle?
        }
        struct Notifications: Codable { let activityToastSeconds: Int }
        struct App: Codable { let launchAtLogin: Bool }
        struct Installation: Codable {
            let hasRegisteredAccount: Bool?
            let firstConnectedAt: Date?
            let accountPathsWereRemoved: Bool?
        }
        let schemaVersion: Int
        let slots: [Entry]
        let refresh: Refresh
        let resetTime: Reset
        let display: Display
        let notifications: Notifications
        let app: App
        let installation: Installation
    }

    private enum Format: CodingKey { case refresh }

    static func read(_ data: Data, decoder: JSONDecoder) throws -> Self {
        struct Header: Decodable {
            let grouped: Bool
            init(from decoder: Decoder) throws {
                grouped = try decoder.container(keyedBy: Format.self).contains(.refresh)
            }
        }
        if try decoder.decode(Header.self, from: data).grouped {
            return Self(try decoder.decode(Grouped.self, from: data))
        }
        return try decoder.decode(Self.self, from: data)
    }

    private init(_ record: Grouped) {
        schemaVersion = record.schemaVersion
        slots = record.slots
        firstAccountRegisteredAt = record.installation.firstConnectedAt
        hasRegisteredAccount = record.installation.hasRegisteredAccount
            ?? (firstAccountRegisteredAt != nil || slots.contains { $0.connection != nil })
        accountPathsWereRemoved = record.installation.accountPathsWereRemoved ?? false
        automaticRefreshEnabled = record.refresh.automatic
        refreshIntervalMinutes = record.refresh.intervalMinutes
        automaticResetPingEnabled = record.resetTime.autoPing
        automaticPingProviders = record.resetTime.automaticPingProviders
        fixedModels = record.resetTime.fixedModels
        resetReminderMinutes = record.resetTime.reminderMinutes
        pingModel = record.resetTime.pingModel
        notchDisplayStyle = record.display.notchStyle
        linkedSessions = record.display.linkedSessions
        showAccountLabels = record.display.showNames
        launchAtLogin = record.app.launchAtLogin
        activityNotificationDurationSeconds = record.notifications.activityToastSeconds
        if let chart = record.display.tokenChart {
            var options = TokenUsageOptions(chartStyle: record.display.weeklyStyle ?? .bar,
                                            retentionMonths: record.display.tokenRangeMonths ?? 12)
            options.displayMode = TokenUsageDisplayMode(rawValue: chart) ?? .heatmap
            tokenUsageOptions = options
        } else { tokenUsageOptions = nil }
    }

    func encode(to encoder: Encoder) throws {
        try Grouped(
            schemaVersion: schemaVersion, slots: slots,
            refresh: .init(automatic: automaticRefreshEnabled, intervalMinutes: refreshIntervalMinutes),
            resetTime: .init(reminderMinutes: resetReminderMinutes, autoPing: automaticResetPingEnabled,
                             pingModel: pingModel, automaticPingProviders: automaticPingProviders, fixedModels: fixedModels),
            display: .init(notchStyle: notchDisplayStyle, linkedSessions: linkedSessions, showNames: showAccountLabels,
                           tokenChart: tokenUsageOptions?.displayMode.rawValue,
                           tokenRangeMonths: tokenUsageOptions?.displayRangeMonths, weeklyStyle: tokenUsageOptions?.chartStyle),
            notifications: .init(activityToastSeconds: activityNotificationDurationSeconds),
            app: .init(launchAtLogin: launchAtLogin),
            installation: .init(hasRegisteredAccount: hasRegisteredAccount, firstConnectedAt: firstAccountRegisteredAt,
                                accountPathsWereRemoved: accountPathsWereRemoved)
        ).encode(to: encoder)
    }

    func document() throws -> AppConfigurationDocument {
        let ordered = slots.sorted { $0.index < $1.index }
        let connections = slots.compactMap(\.connection)
        let paths = slots.compactMap { $0.connection?.folderPath ?? $0.pendingPath }
        guard schemaVersion == 3, ordered.map(\.index) == Array(1...SlotLayout.capacity),
              Set(connections.map(\.id)).count == connections.count,
              slots.allSatisfy({ $0.pendingPath == nil || ($0.connection == nil && $0.pendingPath?.hasPrefix("/") == true) }),
              Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }).count == paths.count,
              connections.allSatisfy({ $0.folderPath.hasPrefix("/") && $0.provider.descriptor != nil }),
              hasRegisteredAccount || (paths.isEmpty && firstAccountRegisteredAt == nil),
              !accountPathsWereRemoved || (hasRegisteredAccount && paths.isEmpty)
        else { throw CocoaError(.fileReadCorruptFile) }
        var names = [String: String]()
        for slot in ordered { names["C\(slot.index)"] = slot.connection?.displayName ?? slot.emptyName }
        var places = [String: Int]()
        for slot in ordered {
            if let count = slot.quotaDecimalPlaces, (1...2).contains(count) { places["C\(slot.index)"] = count }
        }
        let payload = AppPreferencesPayload(
            accountPaths: ordered.map { $0.connection?.folderPath ?? $0.pendingPath ?? "" },
            enabledAccountIDs: ordered.filter { $0.connection?.isVisible ?? $0.emptyVisible ?? true }.map { "C\($0.index)" },
            accountDisplayOrder: slots.map { "C\($0.index)" }, refreshIntervalMinutes: refreshIntervalMinutes,
            resetReminderMinutes: resetReminderMinutes, activityNotificationDurationSeconds: activityNotificationDurationSeconds,
            linkedSessions: linkedSessions, showAccountLabels: showAccountLabels, launchAtLogin: launchAtLogin, accountDisplayNames: names,
            quotaDecimalPlaces: places.isEmpty ? nil : places,
            tokenUsageOptions: tokenUsageOptions, automaticResetPingEnabled: automaticResetPingEnabled,
            automaticPingProviders: automaticPingProviders,
            automaticRefreshEnabled: automaticRefreshEnabled, notchDisplayStyle: notchDisplayStyle, pingModel: pingModel, fixedModels: fixedModels)
        return AppConfigurationDocument(schemaVersion: 3,
            installation: InstallationHistory(hasRegisteredAccount: hasRegisteredAccount, firstAccountRegisteredAt: firstAccountRegisteredAt),
            settings: payload, slots: ordered.map { Slot(index: $0.index, connection: $0.connection, pendingPath: $0.pendingPath) },
            accountPathsWereRemoved: accountPathsWereRemoved)
    }
}
