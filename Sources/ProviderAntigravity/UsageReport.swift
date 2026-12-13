import Foundation
import CoreFoundation
import QuotaCore

enum UsageReport {
    typealias Object = [String: Any]

    /// Match stable bucket IDs, never translated labels or array order.
    static func snapshot(_ data: Data, accountID: String, email: String, now: Date) throws -> AccountSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              root["status"] as? String == "SUCCESS",
              let command = root["command"] as? Object, command["name"] as? String == "usage",
              let payload = command["data"] as? Object, let groups = payload["groups"] as? [Any] else {
            throw AntigravityCLI.Failure.invalid
        }
        let buckets = groups.compactMap { ($0 as? Object)?["buckets"] as? [Any] }
            .flatMap { $0 }.compactMap { $0 as? Object }
        func window(_ prefix: String, weekly: Bool) -> QuotaWindow? {
            let period = weekly ? "weekly" : "5h"
            let id = prefix + "-" + period
            let matches = buckets.filter { $0["id"] as? String == id }
            guard matches.count == 1, let bucket = matches.first,
                  bucket["window"] as? String == period,
                  let fraction = bucket["remaining_fraction"] as? NSNumber,
                  CFGetTypeID(fraction) != CFBooleanGetTypeID(),
                  (0...1).contains(fraction.doubleValue) else { return nil }
            let reset = (bucket["reset_time"] as? String).flatMap { text -> Date? in
                guard text.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#,
                                 options: .regularExpression) != nil else { return nil }
                let parser = ISO8601DateFormatter()
                parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return parser.date(from: text) ?? ISO8601DateFormatter().date(from: text)
            }
            return QuotaWindow(id: id, kind: weekly ? .secondary : .primary,
                               remaining: fraction.doubleValue * 100, resetAt: reset, minutes: weekly ? 10080 : 300)
        }
        let short = window("gemini", weekly: false)
        let weekly = window("gemini", weekly: true)
        let details = [window("3p", weekly: false), window("3p", weekly: true)].compactMap { $0 }
        guard short != nil || weekly != nil || !details.isEmpty else { throw AntigravityCLI.Failure.invalid }
        var state = AccountSnapshot(id: accountID, email: email,
            primaryRemainingPercent: short?.remaining, secondaryRemainingPercent: weekly?.remaining,
            primaryResetAt: short?.resetAt, secondaryResetAt: weekly?.resetAt,
            primaryWindowMinutes: 300, secondaryWindowMinutes: 10080,
            lastUpdated: now, status: .normal, provider: .antigravity)
        state.detailWindows = details
        return state
    }
}
