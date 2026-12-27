import QuotaCore

public typealias LinkedSessionLoader = @MainActor (AccountSnapshot, Set<String>) async -> [String: [SessionActivityAgent]]

@MainActor
public final class DashboardServices {
    public var linkedSessionLoader: LinkedSessionLoader?
    public let manualGate = ManualRequestGate()
    public let probes: UsageWindowProbeStore
    public let tokens: AccountTokenUsageStore
    package let redemption = ResetCreditRedemptionStore()
    public let statuses: [ProviderID: OpenAIServiceStatusStore]

    public init(tokens: AccountTokenUsageStore = AccountTokenUsageStore(),
                probes: UsageWindowProbeStore = UsageWindowProbeStore(),
                statuses: [ProviderID: OpenAIServiceStatusStore] = [:]) {
        self.probes = probes
        self.tokens = tokens
        self.statuses = statuses
    }
}
