import Foundation
import QuotaCore
import SQLite3

/// Read only the local summary index, never conversation titles, previews, search data or workspace paths.
enum AntigravitySessions {
    private struct DatabaseStamp: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init?(_ url: URL) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  let id = attrs[.systemFileNumber] as? NSNumber, let bytes = attrs[.size] as? NSNumber,
                  let date = attrs[.modificationDate] as? Date else { return nil }
            inode = id.uint64Value
            size = bytes.uint64Value
            modified = date
        }
    }

    static func read(home: URL, accountID: String, since: Date, now: Date = Date(), verifiedEmail: String? = nil) -> SessionActivitySnapshot {
        let unavailable = SessionActivitySnapshot.unavailable(accountID: accountID)
        // Foundation shortens /private/var to /var. SQLite NOFOLLOW needs a physical parent path.
        guard home.isFileURL, let parent = realpath(home.path, nil) else { return unavailable }
        defer { free(parent) }
        let root = URL(fileURLWithPath: String(cString: parent), isDirectory: true)
        let url = root.appendingPathComponent("conversation_summaries.db")
        guard FileManager.default.fileExists(atPath: url.path) else { return .empty(accountID: accountID, source: .cli) }
        guard let stamp = DatabaseStamp(url) else { return unavailable }
        var handle: OpaquePointer?
        // A closed WAL database can be read without creating sidecars. Use normal read-only locking
        // while agy is updating a live WAL so its newest activity is visible.
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let shm = URL(fileURLWithPath: url.path + "-shm")
        let hasWAL = FileManager.default.fileExists(atPath: wal.path)
        guard !hasWAL || (DatabaseStamp(wal) != nil && DatabaseStamp(shm) != nil) else { return unavailable }
        guard !FileManager.default.fileExists(atPath: url.path + "-journal") else { return unavailable }
        let path = hasWAL ? url.path : url.absoluteString + "?immutable=1"
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW
        defer { if let handle { sqlite3_close(handle) } }
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let db = handle else { return unavailable }
        sqlite3_busy_timeout(db, 100)
        var columns = Set<String>()
        var info: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(conversation_summaries)", -1, &info, nil) == SQLITE_OK {
            while sqlite3_step(info) == SQLITE_ROW {
                if let key = sqlite3_column_text(info, 1) { columns.insert(String(cString: key)) }
            }
        }
        sqlite3_finalize(info)
        if verifiedEmail != nil && !columns.contains("account_email") {
            // Older indexes have no per-conversation owner. A global login cannot identify a row.
            return .empty(accountID: accountID, source: .cli)
        }
        let identity = verifiedEmail == nil ? "NULL" : "account_email"
        let sql = """
            SELECT conversation_id, parent_conversation_id, status, not_fully_idle,
                   CAST(strftime('%s', last_modified_time) AS INTEGER) AS updated, \(identity)
            FROM conversation_summaries
            WHERE killed = 0 AND ((step_count > 0 AND updated BETWEEN ? AND ?)
                OR status IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_IN_PROGRESS'))
            ORDER BY status IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_IN_PROGRESS') DESC,
                     updated DESC, conversation_id LIMIT 128
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let query = statement
        else { return unavailable }
        defer { sqlite3_finalize(query) }
        let earliest = max(since, now.addingTimeInterval(-900))
        sqlite3_bind_int64(query, 1, Int64(earliest.timeIntervalSince1970.rounded(.up)))
        sqlite3_bind_int64(query, 2, Int64(now.timeIntervalSince1970) + 30)
        func text(_ index: Int32) -> String {
            guard let bytes = sqlite3_column_text(query, index), sqlite3_column_bytes(query, index) <= 96 else { return "" }
            return String(cString: bytes)
        }
        struct Row {
            let id: String
            let parent: String
            let status: SessionActivityStatus
            let updated: Date
        }
        var rows: [Row] = []
        var seen = Set<String>()
        while true {
            if Task.isCancelled { return unavailable }
            let code = sqlite3_step(query)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { return unavailable }
            if let verifiedEmail, text(5).lowercased() != verifiedEmail.lowercased() { continue }
            let id = text(0), parent = text(1)
            guard UUID(uuidString: id) != nil, seen.insert(id).inserted,
                  parent.isEmpty || UUID(uuidString: parent) != nil else { continue }
            let status: SessionActivityStatus
            switch text(2) {
            case "CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_IN_PROGRESS": status = .working
            case "CASCADE_RUN_STATUS_IDLE": status = sqlite3_column_int(query, 3) == 0 ? .waiting : .working
            case "CASCADE_RUN_STATUS_WAITING_FOR_USER", "CASCADE_RUN_STATUS_WAITING": status = .waiting
            default: continue
            }
            var updated = Date(timeIntervalSince1970: sqlite3_column_double(query, 4))
            // During the first turn agy reports zero steps and a year-one timestamp until it
            // commits the first response. Only a recently written local log confirms activity.
            if updated < earliest || sqlite3_column_type(query, 4) == SQLITE_NULL {
                guard status == .working,
                      let url = AntigravityTranscript.file(home: root, session: id),
                      let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      (values.fileSize ?? 0) > 0, let modified = values.contentModificationDate else { continue }
                updated = modified
            }
            guard updated >= earliest, updated <= now.addingTimeInterval(30) else { continue }
            rows.append(Row(id: id, parent: parent, status: status, updated: updated))
        }
        // Discard a closed-file read if the writer reopened or replaced the database mid-query.
        if !hasWAL {
            guard DatabaseStamp(url) == stamp, !FileManager.default.fileExists(atPath: wal.path),
                  !FileManager.default.fileExists(atPath: url.path + "-journal") else { return unavailable }
        }
        let index = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        // A recent descendant can outlive the parent's 15-minute visibility window. Promote
        // the highest visible node rather than reviving an out-of-scope parent.
        var children: [String: [Row]] = [:]
        for row in rows {
            var ancestor = row
            var visited = Set<String>()
            while let parent = index[ancestor.parent], visited.insert(ancestor.id).inserted {
                ancestor = parent
            }
            if ancestor.id != row.id, !visited.contains(ancestor.id) {
                children[ancestor.id, default: []].append(row)
            }
        }
        let sessions = rows.filter { index[$0.parent] == nil }.map { row in
            let model = AntigravityTranscript.lastModel(home: root, session: row.id)
            let descendants = children[row.id] ?? []
            let agents = descendants.map { child in
                SessionActivityAgent(threadID: child.id, parentThreadID: child.parent, taskName: "Gemini 에이전트",
                                     status: child.status, model: AntigravityTranscript.lastModel(home: root, session: child.id))
            }
            let latest = descendants.reduce(row.updated) { max($0, $1.updated) }
            return SessionActivityMainSession(threadID: row.id, source: .cli, taskName: "Antigravity CLI",
                                              status: agents.contains { $0.status == .working } ? .working : row.status,
                                              agents: agents, lastActivityAt: latest, model: model)
        }
        return SessionActivitySnapshot(accountID: accountID, state: .available,
                                       sessions: SessionActivityMainSession.ordered(sessions), source: .cli)
    }
}
