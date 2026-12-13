import Foundation

public struct PlanTier: Equatable, Sendable {
    public enum Rank: Sendable { case unknown, free, go, plus, pro, max, enterprise }
    public let provider: ProviderID
    public let rawCode: String
    public let displayName: String
    public let rank: Rank

    public init(provider: ProviderID, code: String?) {
        self.provider = provider
        let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        rawCode = raw
        let value = provider.descriptor?.plan(raw.lowercased())
        rank = value?.1 ?? .unknown
        displayName = value?.0 ?? (raw.isEmpty ? "—" : raw)
    }
}

extension AccountSnapshot {
    public var planTier: PlanTier { PlanTier(provider: provider, code: planType) }
}
