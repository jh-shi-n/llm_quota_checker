import Foundation
import QuotaCore
import SQLite3

/// Bootstrap on the database queue. Import only registered connections, preserving the old database for rollback.
package final class AppDatabase: @unchecked Sendable {
    package let url: URL
    private let lock = NSLock()
    private var connections: [Connection]?
    private var ready = false
    private var registered = Set<UUID>()

    package func contains(_ id: UUID) -> Bool { lock.withLock { registered.contains(id) } }

    package init(url: URL) { self.url = url }

    package func configure(slots: [Slot]) {
        lock.withLock {
            registered = Set(slots.compactMap { $0.connection?.id })
            if !ready && connections == nil { connections = slots.compactMap(\.connection) }
        }
    }

    package func prepare() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !ready else { return }
        guard let connections else { throw CocoaError(.fileReadCorruptFile) }
        try PrivateSQLiteFiles.prepare(url)
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_URI, nil)
        defer { sqlite3_close(handle); try? PrivateSQLiteFiles.secureExisting(url) }
        guard result == SQLITE_OK, let db = handle else { throw CocoaError(.fileWriteUnknown) }
        sqlite3_busy_timeout(db, 500)
        func run(_ sql: String, _ parameters: [String] = []) throws -> Bool {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw CocoaError(.fileReadCorruptFile)
            }
            defer { sqlite3_finalize(statement) }
            for (index, value) in parameters.enumerated() {
                guard sqlite3_bind_text(statement, Int32(index + 1), value, -1,
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            }
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return false
            case SQLITE_ROW: return true
            default: throw CocoaError(.fileWriteUnknown)
            }
        }
        _ = try run("CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        let migrated = try run("SELECT 1 FROM meta WHERE key='migrated' AND value='1'")
        let old = url.deletingLastPathComponent().appendingPathComponent("token-usage.sqlite")
        let importLegacy = !migrated && !connections.isEmpty && FileManager.default.fileExists(atPath: old.path)
        if importLegacy {
            guard try old.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            _ = try run("ATTACH DATABASE ? AS legacy", [old.absoluteString + "?mode=ro"])
        }
        _ = try run("BEGIN")
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        _ = try run("CREATE TABLE IF NOT EXISTS quota_snapshots(connection_id TEXT PRIMARY KEY, snapshot BLOB NOT NULL, observed_at REAL NOT NULL, expires_at REAL NOT NULL)")
        _ = try run("CREATE TABLE IF NOT EXISTS token_usage(connection_id TEXT PRIMARY KEY, snapshot BLOB NOT NULL, observed_at REAL NOT NULL)")
        _ = try run("CREATE TABLE IF NOT EXISTS ping_history(connection_id TEXT PRIMARY KEY, snapshot BLOB NOT NULL, executed_at REAL NOT NULL)")
        _ = try run("CREATE TABLE IF NOT EXISTS reset_evidence(connection_id TEXT NOT NULL, window_id TEXT NOT NULL, reset_at REAL NOT NULL, observed_at REAL NOT NULL, PRIMARY KEY(connection_id, window_id))")
        _ = try run("CREATE TABLE IF NOT EXISTS usage_intervals(connection_id TEXT PRIMARY KEY, intervals BLOB NOT NULL)")
        _ = try run("CREATE TABLE IF NOT EXISTS scan_cursors(connection_id TEXT NOT NULL, file TEXT NOT NULL, offset INTEGER NOT NULL, PRIMARY KEY(connection_id, file))")
        _ = try run("CREATE TRIGGER IF NOT EXISTS drop_evidence AFTER DELETE ON quota_snapshots BEGIN DELETE FROM reset_evidence WHERE connection_id=OLD.connection_id; END")
        _ = try run("CREATE TRIGGER IF NOT EXISTS drop_cursors AFTER DELETE ON token_usage BEGIN DELETE FROM scan_cursors WHERE connection_id=OLD.connection_id; END")
        if importLegacy {
            for (table, destination, columns) in [
                ("quota_snapshots", "quota_snapshots", "snapshot, updated_at, expires_at"),
                ("account_token_usage_snapshots", "token_usage", "snapshot, updated_at")
            ] where try run("SELECT 1 FROM legacy.sqlite_master WHERE type='table' AND name=?", [table]) {
                for connection in connections {
                    let path = connection.folderPath
                    let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
                    _ = try run("INSERT OR IGNORE INTO \(destination) SELECT ?, \(columns) FROM legacy.\(table) WHERE home_identity IN (?, ?) ORDER BY updated_at DESC LIMIT 1",
                                [connection.id.uuidString, path, canonical])
                }
            }
        }
        _ = try run("INSERT OR REPLACE INTO meta VALUES ('schema_version','1'),('migrated','1')")
        _ = try run("COMMIT")
        ready = true
        self.connections = nil
    }
}
