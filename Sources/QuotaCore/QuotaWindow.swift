import Foundation

public struct QuotaWindow: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case primary, secondary, model }
    public let id: String
    public let kind: Kind
    public let remaining: Double?
    public let resetAt: Date?
    public let minutes: Double?

    public init(id: String, kind: Kind, remaining: Double?, resetAt: Date?, minutes: Double?) {
        self.id = id
        self.kind = kind
        self.remaining = remaining
        self.resetAt = resetAt
        self.minutes = minutes
    }
}

public enum QuotaReport: Equatable, Sendable {
    case windows([QuotaWindow])
    case unlimited
    case unavailable
}
