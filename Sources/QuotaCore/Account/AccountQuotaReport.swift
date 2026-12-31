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
    /// Only the UI consumes this projection. Never supply it to refresh or Ping.
    package var quotaForDisplay: AccountSnapshot {
        guard status == .offline, let reading = offlineReading,
              primaryRemainingPercent == nil, secondaryRemainingPercent == nil else { return self }
        return AccountSnapshot(id: id, primaryRemainingPercent: reading.short.remaining,
                               secondaryRemainingPercent: reading.weekly.remaining,
                               primaryResetAt: reading.short.resetAt, secondaryResetAt: reading.weekly.resetAt,
                               primaryWindowMinutes: reading.short.minutes, secondaryWindowMinutes: reading.weekly.minutes,
                               lastUpdated: reading.date, status: .offline, provider: provider)
    }

    /// The detail panel shows all windows, but the notch has room for two tracks.
    public var notchRemaining: (short: Double?, weekly: Double?) {
        if status == .offline, let reading = offlineReading,
           primaryRemainingPercent == nil, secondaryRemainingPercent == nil {
            return (reading.short.remaining, reading.weekly.remaining)
        }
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
