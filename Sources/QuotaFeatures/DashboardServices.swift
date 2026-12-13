import QuotaCore

@MainActor
public final class DashboardServices {
    public let manualGate = ManualRequestGate()
    public let probes = UsageWindowProbeStore()
    public let tokens: AccountTokenUsageStore
    package let redemption = ResetCreditRedemptionStore()
    public let statuses: [ProviderID: OpenAIServiceStatusStore]

    public init(tokens: AccountTokenUsageStore = AccountTokenUsageStore(),
                statuses: [ProviderID: OpenAIServiceStatusStore] = [:]) {
        self.tokens = tokens
        self.statuses = statuses
    }
}
