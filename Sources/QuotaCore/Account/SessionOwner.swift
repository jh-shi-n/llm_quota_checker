import Foundation
import CryptoKit

package enum SessionOwner {
    /// Length-prefix both fields so different pairs cannot encode to the same input.
    package static func key(user: String?, workspace: String?) -> String? {
        guard let user, let workspace, !user.isEmpty, !workspace.isEmpty else { return nil }
        return Data(SHA256.hash(data: Data("\(user.utf8.count):\(user)\(workspace.utf8.count):\(workspace)".utf8))).base64EncodedString()
    }
}

extension AccountConfig {
    package var loginModifiedAt: Date? {
        guard provider == .codex, let attrs = try? FileManager.default.attributesOfItem(atPath: authFile.path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    /// Version stamp only. Never open or copy the credential file.
    package var loginRevision: String? {
        guard provider == .codex,
              let attrs = try? FileManager.default.attributesOfItem(atPath: authFile.path),
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let date = attrs[.modificationDate] as? Date else { return nil }
        return "\(inode)-\(date.timeIntervalSince1970.bitPattern)"
    }
}
