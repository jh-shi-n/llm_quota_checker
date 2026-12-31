import Foundation
import QuotaCore
import SQLite3

/// Uses the same app.sqlite and serial database queue as quota and token snapshots.
package struct SQLitePingHistoryStore: PingHistoryRepository {
    private static let maxBytes = 4096
    private let database: AppDatabase

    package init(database: AppDatabase) {
        self.database = database
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try database.prepare()
        var handle: OpaquePointer?
        defer { sqlite3_close(handle); try? PrivateSQLiteFiles.secureExisting(database.url) }
        // macOS aliases /var to /private/var. Resolve the parent only, never a linked DB file.
        guard let parent = realpath(database.url.deletingLastPathComponent().path, nil) else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + database.url.lastPathComponent
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let db = handle else { throw CocoaError(.fileReadUnknown) }
        sqlite3_busy_timeout(db, 500)
        return try body(db)
    }

    private func statement<T>(_ db: OpaquePointer, _ sql: String, ids: [UUID] = [],
                              _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { sqlite3_finalize(statement) }
        for (index, id) in ids.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), id.uuidString, -1,
                                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        return try body(statement)
    }

    package func save(_ ping: StoredPing, for connection: UUID) throws {
        let payload = try JSONEncoder().encode(ping)
        guard payload.count <= Self.maxBytes else { throw CocoaError(.fileWriteUnknown) }
        let sql = """
            INSERT INTO ping_history(connection_id, snapshot, executed_at) VALUES (?, ?, ?)
            ON CONFLICT(connection_id) DO UPDATE SET snapshot=excluded.snapshot, executed_at=excluded.executed_at
            WHERE excluded.executed_at >= ping_history.executed_at
            """
        try withDatabase { db in
            try statement(db, sql, ids: [connection]) { query in
                let bound = payload.withUnsafeBytes {
                    sqlite3_bind_blob(query, 2, $0.baseAddress, Int32($0.count),
                                      unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                guard bound == SQLITE_OK,
                      sqlite3_bind_double(query, 3, ping.executedAt.timeIntervalSince1970) == SQLITE_OK,
                      sqlite3_step(query) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    /// Only committed connection changes prune rows. A stale quota cache never removes a Ping.
    package func prune(keeping connections: Set<UUID>) throws {
        guard FileManager.default.fileExists(atPath: database.url.path) else { return }
        try withDatabase { db in
            let parameters = Array(repeating: "?", count: connections.count).joined(separator: ",")
            let condition = connections.isEmpty ? "" : " WHERE connection_id NOT IN (\(parameters))"
            // The committed connection list also owns the local token observation intervals.
            try statement(db, "DELETE FROM usage_intervals" + condition, ids: Array(connections)) { query in
                guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
            try statement(db, "DELETE FROM ping_history" + condition, ids: Array(connections)) { query in
                guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    package func latest(for connection: UUID) throws -> StoredPing? {
        guard FileManager.default.fileExists(atPath: database.url.path) else { return nil }
        return try withDatabase { db in
            let sql = "SELECT snapshot, executed_at FROM ping_history WHERE connection_id = ?"
            return try statement(db, sql, ids: [connection]) { query in
                let step = sqlite3_step(query)
                if step == SQLITE_DONE { return nil }
                guard step == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
                let count = Int(sqlite3_column_bytes(query, 0))
                guard (1...Self.maxBytes).contains(count), let bytes = sqlite3_column_blob(query, 0),
                      let ping = try? JSONDecoder().decode(StoredPing.self, from: Data(bytes: bytes, count: count)),
                      abs(ping.executedAt.timeIntervalSince1970 - sqlite3_column_double(query, 1)) < 0.000_001 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return ping
            }
        }
    }
}
