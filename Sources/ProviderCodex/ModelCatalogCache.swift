import QuotaCore
import QuotaInfrastructure
import CryptoKit
import Foundation

/// Only bundled model metadata is cached.
public final class ModelCatalogCache: @unchecked Sendable {
    private let root: URL
    private let lock = NSLock()
    private var keys = [String: URL]()

    public init(directory: URL = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory).appendingPathComponent(AppVersion.dataFolder)) {
        root = directory
    }

    private func fingerprint(_ executable: URL) -> String? {
        let file = executable.resolvingSymlinksInPath()
        guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate, let size = values.fileSize else { return nil }
        return "\(file.path)|\(size)|\(modified.timeIntervalSince1970)"
    }

    public func register(_ executable: URL, version: String) {
        guard let key = fingerprint(executable) else { return }
        let digest = SHA256.hash(data: Data((key + "|" + version).utf8)).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        defer { lock.unlock() }
        keys[key] = root.appendingPathComponent("codex-model-catalog-\(digest).json")
    }

    private func location(_ executable: URL) -> URL? {
        guard let key = fingerprint(executable) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return keys[key]
    }

    public func hasVersion(for executable: URL) -> Bool { location(executable) != nil }

    public func models(for executable: URL) -> [String: Any]? {
        guard let url = location(executable),
              let input = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? input.close() }
        guard let bytes = try? input.read(upToCount: 4_194_305), bytes.count <= 4_194_304,
              let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              object["models"] is [[String: Any]] else { return nil }
        return object
    }

    public func save(_ data: Data, executable: URL) {
        guard let url = location(executable), data.count <= 4_194_304 else { return }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
        } catch { return }
    }
}
