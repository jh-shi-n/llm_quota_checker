import Foundation
import QuotaCore

extension AccountState {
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
        return hasNoFixedLimit && status == .normal ? .unlimited : .unavailable
    }
}
