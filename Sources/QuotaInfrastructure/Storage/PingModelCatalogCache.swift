import CryptoKit
import Foundation
import QuotaCore

/// Isolated display cache. The actual Ping validates its selection independently.
public actor PingModelCatalogCache {
    private struct Record: Codable {
        let version: Int
        let provider: String
        let contextID: String
        let fetchedAt: Date
        let models: [String]
    }

    private struct Fetch {
        let id: UUID
        let context: String
        let task: Task<[String], Never>
    }

    private let directory: URL
    private let executable: @Sendable (ProviderID) -> URL?
    private let fetch: @Sendable (ProviderID) async -> [String]
    private let now: @Sendable () -> Date
    private var running = [ProviderID: Fetch]()

    public init(directory: URL = URL.cachesDirectory.appendingPathComponent("CodexQuotaMonitor"),
                now: @escaping @Sendable () -> Date = { Date() },
                executable: @escaping @Sendable (ProviderID) -> URL?,
                fetch: @escaping @Sendable (ProviderID) async -> [String]) {
        self.directory = directory
        self.executable = executable
        self.fetch = fetch
        self.now = now
    }

    private func context(_ id: ProviderID, _ connections: [UUID]) -> String? {
        guard let url = executable(id)?.resolvingSymlinksInPath(),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
              values.isRegularFile == true, let date = values.contentModificationDate, let size = values.fileSize else { return nil }
        let scope = connections.map(\.uuidString).sorted().joined(separator: ",")
        let key = "\(id.rawValue)|\(scope)|\(url.path)|\(size)|\(date.timeIntervalSince1970)"
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func valid(_ values: [String], for id: ProviderID) -> Bool {
        !values.isEmpty && values.count <= 512 && Set(values).count == values.count && values.allSatisfy(id.acceptsPingModel)
    }

    private func read(_ file: URL, id: ProviderID, key: String) -> PingModelCatalog {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let meta = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]),
              meta.isSymbolicLink == false, meta.isRegularFile == true, let size = meta.fileSize, size <= 100_000,
              let data = try? Data(contentsOf: file), let row = try? decoder.decode(Record.self, from: data),
              row.version == 1, row.provider == id.rawValue, row.contextID == key, valid(row.models, for: id)
        else { return PingModelCatalog([], stale: true) }
        let age = now().timeIntervalSince(row.fetchedAt)
        return PingModelCatalog(row.models, stale: age < 0 || age >= 900)
    }

    private func safeDirectory() -> Bool {
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let attrs = try? manager.attributesOfItem(atPath: directory.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              attrs[.ownerAccountID] as? UInt32 == getuid() else { return false }
        return (try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)) != nil
    }

    public func load(_ id: ProviderID, connections: [UUID], request: CatalogRequest) async -> PingModelCatalog {
        guard !Task.isCancelled, !connections.isEmpty, id.capabilities.windowAnchorPing,
              id.rawValue.range(of: #"^[a-z0-9_-]{1,48}\z"#, options: .regularExpression) != nil,
              let key = context(id, connections) else { return PingModelCatalog([], stale: true) }
        let file = directory.appendingPathComponent("models-\(id.rawValue).json")
        let cached = safeDirectory() ? read(file, id: id, key: key) : PingModelCatalog([], stale: true)
        if let previous = running[id], previous.context != key {
            previous.task.cancel()
            running[id] = nil
        }
        guard request == .refresh else { return cached }
        let job: Fetch
        if let current = running[id] { job = current }
        else {
            job = Fetch(id: UUID(), context: key, task: Task { [fetch] in await fetch(id) })
            running[id] = job
        }
        let models = await job.task.value
        let owns = running[id]?.id == job.id
        if owns { running[id] = nil }
        guard !job.task.isCancelled, context(id, connections) == key else { return PingModelCatalog([], stale: true) }
        guard valid(models, for: id) else { return PingModelCatalog(cached.models, stale: true) }
        if owns, safeDirectory() {
            let row = Record(version: 1, provider: id.rawValue, contextID: key, fetchedAt: now(), models: models)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(row) {
                let temp = directory.appendingPathComponent(UUID().uuidString)
                let manager = FileManager.default
                if manager.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) {
                    if rename(temp.path, file.path) != 0 { try? manager.removeItem(at: temp) }
                }
            }
        }
        return PingModelCatalog(models)
    }
}
