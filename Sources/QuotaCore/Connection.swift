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
    public init(index: Int, connection: Connection? = nil) {
        self.index = index
        self.connection = connection
    }
}

public struct ProviderID: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let codex = Self(rawValue: "codex")
    public static let claude = Self(rawValue: "claude")
}

public struct ProviderCapabilities: Sendable {
    public enum SessionMode: Sendable { case recentActivity, liveProcess }
    public enum TokenScope: Sendable { case serverAccount, localFolder }

    public let resetCredits: Bool
    public let windowAnchorPing: Bool
    public let loginExpiry: Bool
    public let sessionActivity: SessionMode?
    public let tokenUsage: TokenScope?
    public let serviceStatusURL: URL?
    public let legacyCleanup: Bool

    public init(resetCredits: Bool, windowAnchorPing: Bool, loginExpiry: Bool,
                sessionActivity: SessionMode?, tokenUsage: TokenScope?, serviceStatusURL: URL?,
                legacyCleanup: Bool = false) {
        self.legacyCleanup = legacyCleanup
        self.resetCredits = resetCredits
        self.windowAnchorPing = windowAnchorPing
        self.loginExpiry = loginExpiry
        self.sessionActivity = sessionActivity
        self.tokenUsage = tokenUsage
        self.serviceStatusURL = serviceStatusURL
    }
}

public protocol ProviderAdapter: Sendable {
    associatedtype Configuration: Sendable
    associatedtype Snapshot: Sendable
    func state(for config: Configuration) async -> Snapshot
}
