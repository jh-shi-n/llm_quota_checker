import Foundation
import CoreFoundation
import QuotaCore

enum UsageReport {
    typealias Object = [String: Any]

    /// Match stable bucket IDs, never translated labels or array order.
    static func snapshot(_ data: Data, accountID: String, email: String, now: Date,
                         requestedAt: Date? = nil) throws -> AccountSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              root["status"] as? String == "SUCCESS",
              let command = root["command"] as? Object, command["name"] as? String == "usage",
              let payload = command["data"] as? Object, let groups = payload["groups"] as? [Any] else {
            throw AntigravityCLI.Failure.invalid
        }
        var ambiguousQuota = false
        var buckets: [Object] = []
        for group in groups {
            guard let rows = (group as? Object)?["buckets"] as? [Any] else {
                ambiguousQuota = true
                continue
            }
            for row in rows {
                guard let bucket = row as? Object, let id = bucket["id"] as? String, !id.isEmpty,
                      id == id.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    ambiguousQuota = true
                    continue
                }
                buckets.append(bucket)
            }
        }
        func window(_ prefix: String, weekly: Bool) -> QuotaWindow? {
            let period = weekly ? "weekly" : "5h"
            let id = prefix + "-" + period
            let matches = buckets.filter { $0["id"] as? String == id }
            guard !matches.isEmpty else { return nil }
            guard matches.count == 1, let bucket = matches.first,
                  bucket["window"] as? String == period,
                  let fraction = bucket["remaining_fraction"] as? NSNumber,
                  CFGetTypeID(fraction) != CFBooleanGetTypeID(),
                  (0...1).contains(fraction.doubleValue) else {
                if prefix == "gemini" { ambiguousQuota = true }
                return nil
            }
            let reset = (bucket["reset_time"] as? String).flatMap { text -> Date? in
                guard text.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#,
                                 options: .regularExpression) != nil else { return nil }
                let parser = ISO8601DateFormatter()
                parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return parser.date(from: text) ?? ISO8601DateFormatter().date(from: text)
            }
            // agy may quote a moving full-duration estimate until the first request starts the window.
            let minutes: Double = weekly ? 10080 : 300
            if prefix == "gemini", let raw = bucket["reset_time"], !(raw is NSNull), reset == nil {
                ambiguousQuota = true
            }
            // Only suppress a projected start during this quota read, allowing one second for
            // timestamp rounding. A ping just before the read can still leave the display at 100%.
            let start = min(requestedAt ?? now, now).addingTimeInterval(-1)
            let end = now.addingTimeInterval(1)
            let unstarted = prefix == "gemini" && fraction.doubleValue == 1
                && reset.map { (start...end).contains($0.addingTimeInterval(-minutes * 60)) } == true
            return QuotaWindow(id: id, kind: weekly ? .secondary : .primary,
                               remaining: fraction.doubleValue * 100, resetAt: unstarted ? nil : reset, minutes: minutes)
        }
        let short = window("gemini", weekly: false)
        let weekly = window("gemini", weekly: true)
        let details = [window("3p", weekly: false), window("3p", weekly: true)].compactMap { $0 }
        guard short != nil || weekly != nil || !details.isEmpty else { throw AntigravityCLI.Failure.invalid }
        let plan = AntigravityLocalData.validTier((payload["plan_tier"] ?? root["plan_tier"]) as? String)
        var state = AccountSnapshot(id: accountID, email: email, planType: plan,
            primaryRemainingPercent: short?.remaining, secondaryRemainingPercent: weekly?.remaining,
            primaryResetAt: short?.resetAt, secondaryResetAt: weekly?.resetAt,
            primaryWindowMinutes: short?.minutes, secondaryWindowMinutes: weekly?.minutes,
            lastUpdated: now, status: .normal, provider: .antigravity)
        state.ambiguousPingQuota = ambiguousQuota
        state.detailWindows = details
        return state
    }
}
