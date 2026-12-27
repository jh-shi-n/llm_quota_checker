import Foundation
import QuotaCore

extension StoredPing {
    /// Never restore a quota or login from history. The current account supplies both.
    func presentation(for account: AccountSnapshot) -> UsageWindowProbePresentationResult? {
        guard matches(account) else { return nil }
        var confirmation: ResetTimeConfirmationResult?
        if let primary, let secondary {
            confirmation = .init(primary: primary, secondary: secondary, account: nil,
                                 lastRefreshSucceeded: refreshed == true, isCurrentAccount: true, queryCount: 0)
        }
        let metadata = UsageWindowProbeCommandMetadata(
            displayName: account.provider.displayName,
            modelIdentifier: model ?? ""
        )
        let result = UsageWindowProbeResult(
            accountID: account.id, status: status, startedAt: executedAt, completedAt: completedAt,
            usage: usage, failureCategory: failure,
            userMessage: status == .failure ? failure?.displayReason : nil,
            commandMetadata: metadata, executedAt: executedAt
        )
        return .init(result: result, quotaRefreshSucceeded: refreshed, resetConfirmation: confirmation)
    }
}
