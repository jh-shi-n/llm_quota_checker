import Foundation

extension AccountSnapshot {
    public var quotaReport: QuotaReport {
        var windows = [QuotaWindow]()
        if primaryUsedPercent != nil || primaryResetAt != nil {
            windows.append(.init(id: "primary", kind: .primary, remaining: primaryRemainingPercent,
                                 resetAt: primaryResetAt, minutes: primaryWindowMinutes))
        }
        if secondaryUsedPercent != nil || secondaryResetAt != nil {
            windows.append(.init(id: "secondary", kind: .secondary, remaining: secondaryRemainingPercent,
                                 resetAt: secondaryResetAt, minutes: secondaryWindowMinutes))
        }
        windows += additionalWindows
        if !windows.isEmpty { return .windows(windows) }
        return hasNoFixedLimit && (status == .normal || status == .offline) ? .unlimited : .unavailable
    }
}

extension AccountSnapshot {
    /// The detail panel shows all windows, but the notch has room for two tracks.
    public var notchRemaining: (short: Double?, weekly: Double?) {
        let models = additionalWindows.filter { $0.kind == .model }.compactMap(\.remaining)
        if primaryRemainingPercent == nil, let weekly = secondaryRemainingPercent, let model = models.min() {
            return (weekly, model)
        }
        if (primaryWindowMinutes ?? 300) > (secondaryWindowMinutes ?? 10080), let shorter = secondaryRemainingPercent {
            return (shorter, (models + [primaryRemainingPercent].compactMap { $0 }).min())
        }
        return (primaryRemainingPercent, (models + [secondaryRemainingPercent].compactMap { $0 }).min())
    }
}
