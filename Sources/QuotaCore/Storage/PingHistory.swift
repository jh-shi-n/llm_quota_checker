import CryptoKit
import Foundation

/// Only these confirmation codes survive a restart. The live quota snapshot never does here.
public enum ResetTimeConfirmationStatus: String, Codable, Sendable {
    case checking, stableObserved, movingObserved, unavailable, superseded, notApplicable
}

package protocol PingHistoryRepository: Sendable {
    func prune(keeping connections: Set<UUID>) throws
    func latest(for connection: UUID) throws -> StoredPing?
    func save(_ ping: StoredPing, for connection: UUID) throws
}

/// One bounded summary per connection. Do not serialize the process result or account itself.
package struct StoredPing: Codable, Equatable, Sendable {
    private let identity: Data
    package let executedAt: Date
    package let completedAt: Date
    package let status: UsageWindowProbeResultStatus
    package let failure: UsageWindowProbeFailureCategory?
    package let usage: UsageWindowProbeTokenUsage?
    package let model: String?
    package let refreshed: Bool?
    package let primary: ResetTimeConfirmationStatus?
    package let secondary: ResetTimeConfirmationStatus?

    package init?(account: AccountSnapshot, result: UsageWindowProbeResult, refreshed: Bool?,
                  primary: ResetTimeConfirmationStatus?, secondary: ResetTimeConfirmationStatus?) {
        guard let identity = Self.identity(for: account), result.accountID == account.id,
              let executed = result.executedAt else { return nil }
        self.identity = identity
        executedAt = executed
        completedAt = result.completedAt
        status = result.status
        failure = result.failureCategory
        usage = result.usage
        let identifier = result.commandMetadata.modelIdentifier
        model = Self.validModel(identifier, for: account.provider) ? identifier : nil
        self.refreshed = refreshed
        self.primary = primary
        self.secondary = secondary
    }

    private static func validModel(_ model: String, for provider: ProviderID) -> Bool {
        provider.acceptsPingModel(model) ||
            (provider.capabilities.pingPolicy == .selectableModel && model == UsageWindowProbeCommandMetadata.modelIdentifier)
    }

    /// A CLI can switch login or organization without changing the connection UUID.
    private static func identity(for account: AccountSnapshot) -> Data? {
        guard let connection = account.connectionID, let email = account.email, !email.isEmpty else { return nil }
        let fields = [connection.uuidString, account.provider.rawValue, email, account.planType, account.verifiedLoginID]
        guard let bytes = try? JSONEncoder().encode(fields) else { return nil }
        return Data(SHA256.hash(data: bytes))
    }

    package func matches(_ account: AccountSnapshot) -> Bool {
        guard identity == Self.identity(for: account),
              executedAt.timeIntervalSince1970.isFinite,
              completedAt.timeIntervalSince1970.isFinite,
              model.map({ Self.validModel($0, for: account.provider) }) ?? true else { return false }
        return [usage?.inputTokens, usage?.outputTokens, usage?.totalTokens].compactMap { $0 }.allSatisfy { $0 >= 0 }
    }
}
