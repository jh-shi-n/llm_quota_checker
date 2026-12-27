import Foundation

public protocol ProviderAdapter: Sendable {
    var config: AccountConfig { get }
    var resetCredits: (any ResetCreditCapability)? { get }
    var windowAnchor: (any WindowAnchorCapability)? { get }
    func verify() async -> AccountSnapshot
    func fetchQuota() async -> AccountSnapshot
    func sessionActivity() async -> SessionActivitySnapshot
    /// Only a foreground account detail may request a provider's provisional display name.
    func sessionActivityForDetail() async -> SessionActivitySnapshot
    func tokenUsage(expectedEmail: String?) async -> Result<AccountTokenUsage, CodexQuotaServiceError>
}

public extension ProviderAdapter {
    var resetCredits: (any ResetCreditCapability)? { nil }
    var windowAnchor: (any WindowAnchorCapability)? { nil }
    func verify() async -> AccountSnapshot { await fetchQuota() }
    func sessionActivityForDetail() async -> SessionActivitySnapshot { await sessionActivity() }
}

public protocol ResetCreditCapability: Sendable {
    func consume(creditID: String, key: String, expected: AccountSnapshot) async -> Result<ResetCreditOutcome, CodexQuotaServiceError>
}

public protocol WindowAnchorCapability: Sendable {
    func ping(selection: PingModelSelection, expected: AccountSnapshot) async -> UsageWindowProbeResult
}
