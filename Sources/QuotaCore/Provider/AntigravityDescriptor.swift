import Foundation

extension ProviderDescriptor {
    public static let antigravity = ProviderDescriptor(
        .antigravity, name: "Gemini", folder: ".gemini/antigravity-cli", environmentKey: "",
        capabilities: .init(resetCredits: false, windowAnchorPing: true, loginExpiry: false,
                            sessionActivity: .recentActivity, tokenSource: .antigravityLocal,
                            serviceStatusURL: URL(string: "https://aistudio.google.com/status"),
                            usesCurrentLogin: true, resetClock: .fixed, badgeTint: .blue, serviceName: "Gemini",
                            pingPolicy: .automaticModel),
        plan: AntigravityPlanCatalog.lookup,
        acceptsModel: { $0.hasPrefix("gemini-") && $0.count > 7 && !$0.lowercased().contains("orchestrator") }
    ) { $0.isCurrentHome(".gemini/antigravity-cli") }
}

enum AntigravityPlanCatalog {
    static func lookup(_ code: String) -> (String, PlanTier.Rank)? {
        switch code.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ") {
        case "free", "free tier", "google ai free": ("무료", .free)
        case "plus", "google ai plus": ("AI Plus", .plus)
        case "pro", "google ai pro": ("AI Pro", .pro)
        case "ultra", "google ai ultra": ("AI Ultra", .max)
        case "enterprise", "google ai enterprise", "gemini enterprise": ("엔터프라이즈", .enterprise)
        case "standard", "standard tier": ("Standard", .pro)
        case "": ("등급 미확인", .unknown)
        default: nil
        }
    }
}
