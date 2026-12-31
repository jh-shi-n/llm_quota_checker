import Foundation

extension ProviderDescriptor {
    public static let claude = ProviderDescriptor(.claude, name: "Claude", folder: ".claude", environmentKey: "CLAUDE_CONFIG_DIR",
        capabilities: .init(resetCredits: false, windowAnchorPing: true, loginExpiry: true,
                            sessionActivity: .liveProcess, tokenSource: .claudeLocal,
                            serviceStatusURL: URL(string: "https://status.claude.com/"), legacyCleanup: true,
                            resetClock: .fixed, badgeTint: .orange, serviceName: "Claude",
                            pingPolicy: .automaticModel, pingModelAliases: ["haiku", "sonnet", "opus"], requiresQuotaOwner: true),
        plan: ClaudePlanCatalog.lookup) { home in
        home.contains(".credentials.json") || (home.contains("settings.json") && home.contains("projects", directory: true))
            || home.matchesFolder(".claude")
    }
}

enum ClaudePlanCatalog {
    static func lookup(_ code: String) -> (String, PlanTier.Rank)? {
        switch code {
        case "free": ("무료", .free)
        case "pro", "prolite", "promax": ("프로", .pro)
        case "team", "business": ("비즈니스", .pro)
        case "enterprise": ("엔터프라이즈", .enterprise)
        case "edu": ("교육", .plus)
        case "max", "max5x", "max20x": ("Max", .max)
        case "ultra": ("Ultra", .max)
        default: nil
        }
    }
}
