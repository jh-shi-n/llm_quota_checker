import Foundation

public struct Connection: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let folderPath: String
    public let provider: ProviderID
    public let connectedAt: Date
    public var displayName: String?
    public var isVisible: Bool

    public init(folderPath: String, provider: ProviderID, connectedAt: Date = Date()) {
        id = UUID()
        self.folderPath = folderPath
        self.provider = provider
        self.connectedAt = connectedAt
        isVisible = true
    }
}

public struct Slot: Codable, Equatable, Sendable {
    public let index: Int
    public var connection: Connection?
    /// Preserve the original path without creating an identity or running a CLI.
    public let pendingPath: String?
    public var path: String { connection?.folderPath ?? pendingPath ?? "" }

    public init(index: Int, connection: Connection? = nil, pendingPath: String? = nil) {
        self.pendingPath = pendingPath
        self.index = index
        self.connection = connection
    }
}

public struct ProviderID: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let id = Self(rawValue: try container.decode(String.self))
        guard id.descriptor != nil else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unregistered provider")
        }
        self = id
    }

    public static let codex = Self(rawValue: "codex")
    public static let antigravity = Self(rawValue: "antigravity")
    public static let claude = Self(rawValue: "claude")
}

public struct ProviderCapabilities: Sendable {
    public enum SessionMode: Sendable { case recentActivity, liveProcess }
    public enum TokenScope: Sendable { case serverAccount, localFolder }

    public enum ResetClock: Sendable { case observed, fixed }
    public enum BadgeTint: Sendable { case white, orange, blue }
    public enum PingPolicy: Sendable { case selectableModel, automaticModel }
    public let usesCurrentLogin: Bool
    public let resetClock: ResetClock
    public let badgeTint: BadgeTint
    public let serviceName: String
    public let groupsStatusByProduct: Bool
    public let usageRestrictions: Bool
    public let resetCredits: Bool
    public let windowAnchorPing: Bool
    public let pingPolicy: PingPolicy
    /// Stable CLI aliases for providers without a list command. The first is the automatic choice.
    public let pingModelAliases: [String]
    public let requiresQuotaOwner: Bool
    public let loginExpiry: Bool
    public let sessionActivity: SessionMode?
    public let tokenSource: AccountTokenUsage.Source?
    public var tokenUsage: TokenScope? {
        switch tokenSource {
        case .server: .serverAccount
        case .antigravityLocal, .claudeLocal: .localFolder
        case .claudeTelemetry, nil: nil
        }
    }
    public let serviceStatusURL: URL?
    public let legacyCleanup: Bool

    public init(resetCredits: Bool, windowAnchorPing: Bool, loginExpiry: Bool,
                sessionActivity: SessionMode?, tokenSource: AccountTokenUsage.Source?, serviceStatusURL: URL?,
                legacyCleanup: Bool = false, usesCurrentLogin: Bool = false, resetClock: ResetClock = .observed,
                badgeTint: BadgeTint = .white, serviceName: String = "", groupsStatusByProduct: Bool = false,
                usageRestrictions: Bool = false, pingPolicy: PingPolicy = .selectableModel,
                pingModelAliases: [String] = [], requiresQuotaOwner: Bool = false) {
        self.requiresQuotaOwner = requiresQuotaOwner
        self.usesCurrentLogin = usesCurrentLogin
        self.usageRestrictions = usageRestrictions
        self.resetClock = resetClock
        self.badgeTint = badgeTint
        self.serviceName = serviceName
        self.groupsStatusByProduct = groupsStatusByProduct
        self.legacyCleanup = legacyCleanup
        self.resetCredits = resetCredits
        self.windowAnchorPing = windowAnchorPing
        self.pingPolicy = pingPolicy
        self.pingModelAliases = pingModelAliases
        self.loginExpiry = loginExpiry
        self.sessionActivity = sessionActivity
        self.tokenSource = tokenSource
        self.serviceStatusURL = serviceStatusURL
    }
}
