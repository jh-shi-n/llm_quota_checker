import Foundation
public protocol LegacySnapshotSource: Sendable {
    func hasSnapshot(home: URL) -> Bool
    func readSnapshot(for config: AccountConfig) -> AccountSnapshot
}
