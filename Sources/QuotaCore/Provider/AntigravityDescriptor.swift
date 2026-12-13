import Foundation

extension ProviderDescriptor {
    public static let antigravity = ProviderDescriptor(
        .antigravity, name: "Gemini", folder: ".gemini/antigravity-cli", environmentKey: "",
        capabilities: .init(resetCredits: false, windowAnchorPing: false, loginExpiry: false,
                            sessionActivity: nil, tokenUsage: nil, serviceStatusURL: nil,
                            usesCurrentLogin: true, resetClock: .fixed, serviceName: "Antigravity")
    ) { $0.isCurrentHome(".gemini/antigravity-cli") }
}
