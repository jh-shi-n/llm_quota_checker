import Foundation

package enum AppUpdateNoticeAction: String, CaseIterable, Sendable {
    case open
    case later
    case skip

    package var title: String {
        switch self {
        case .open: "업데이트 설정 열기"
        case .later: "나중에"
        case .skip: "이 버전 건너뛰기"
        }
    }
}

/// Local decisions never disable the manual installer. Each decision belongs to a single release.
struct UpdateNoticeHistory {
    private let defaults: UserDefaults
    private enum Choice: String, Codable { case delivered, later, skip, opened }
    private struct Record: Codable {
        let choice: Choice
        let date: Date
    }

    init(defaults: UserDefaults) { self.defaults = defaults }

    private static let lastDeliveryKey = "CodexQuotaMonitor.lastDeliveredUpdate"
    var lastDelivered: String? {
        get { defaults.string(forKey: Self.lastDeliveryKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.lastDeliveryKey) }
    }

    private func key(_ version: String) -> String { "CodexQuotaMonitor.updateNotice." + version }

    private func record(_ version: String) -> Record? {
        guard let data = defaults.data(forKey: key(version)) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    func shouldShow(_ version: String, at date: Date) -> Bool {
        guard let record = record(version) else { return true }
        switch record.choice {
        case .skip, .opened: return false
        case .delivered: return true
        case .later: return reminderDelay(version, at: date) == nil
        }
    }

    func reminderDelay(_ version: String, at date: Date) -> TimeInterval? {
        guard let record = record(version), record.choice == .later else { return nil }
        let elapsed = max(0, date.timeIntervalSince(record.date))
        return elapsed < 86_400 ? 86_400 - elapsed : nil
    }

    func delivered(_ version: String) -> Bool { record(version)?.choice == .delivered }

    func needsDelivery(_ version: String, at date: Date) -> Bool {
        shouldShow(version, at: date) && !delivered(version)
    }

    func save(_ version: String, action: AppUpdateNoticeAction?, at date: Date) {
        let choice: Choice = switch action {
        case .open: .opened
        case .later: .later
        case .skip: .skip
        case nil: .delivered
        }
        if let data = try? JSONEncoder().encode(Record(choice: choice, date: date)) {
            defaults.set(data, forKey: key(version))
            if choice == .delivered { lastDelivered = version }
        }
    }
}
