import Foundation
import QuotaCore
import SQLite3

/// Only the foreground detail may use the CLI's short provisional name for an untitled root.
enum AntigravitySessions {
    private static let initialCharacters = CharacterSet.letters.union(.decimalDigits)
        .union(CharacterSet(charactersIn: " -.,?!()…"))

    /// Reject the whole label if the first line resembles private data. Never retain the input.
    static func initialName(_ preview: String) -> String? {
        let line = preview.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, line.unicodeScalars.allSatisfy(initialCharacters.contains),
              line.range(of: #"[a-zA-Z0-9-]{20,}|\d(?:[ .()-]*\d){5,}|[a-zA-Z0-9]\.[a-zA-Z]{2,}"#,
                         options: .regularExpression) == nil else { return nil }
        let compact = line.lowercased().filter { $0.isLetter || $0.isNumber }
        let protected = ["password", "passwd", "passcode", "passphrase", "secret", "token", "bearer",
                         "apikey", "privatekey", "accesskey", "authorization", "credential", "cookie", "otp",
                         "비밀번호", "비번", "암호", "인증", "토큰", "보안키", "비밀키", "전화번호", "주민등록"]
        guard !protected.contains(where: compact.contains),
              let normalized = SessionActivityMetadataSanitizer.text(line) else { return nil }
        return normalized.count > 32 ? String(normalized.prefix(31)) + "…" : normalized
    }

    private static func columns(_ db: OpaquePointer) -> Set<String>? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(conversation_summaries)", -1, &statement, nil) == SQLITE_OK,
              let query = statement else { return nil }
        defer { sqlite3_finalize(query) }
        var names: Set<String> = []
        while true {
            let code = sqlite3_step(query)
            if code == SQLITE_DONE { return names }
            guard code == SQLITE_ROW, let name = sqlite3_column_text(query, 1) else { return nil }
            names.insert(String(cString: name))
        }
    }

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

    static func read(home: URL, accountID: String, since: Date, now reference: Date? = nil,
                     forDetail: Bool = false) -> SessionActivitySnapshot {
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
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return unavailable }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        guard sqlite3_exec(db, "SELECT 1 FROM sqlite_master LIMIT 1", nil, nil, nil) == SQLITE_OK,
              let fields = columns(db) else { return unavailable }
        // Capture the cutoff after SQLite pins its read snapshot, not before opening the file.
        let now = reference ?? Date()
        let title = fields.contains("title") ? "title" : "NULL"
        let isRoot = "COALESCE(parent_conversation_id, '') = ''"
        let hasNoTitle = "COALESCE(trim(\(title), char(9,10,11,12,13,32,160,12288)), '') = ''"
        let initial = forDetail && fields.contains("preview")
            ? "CASE WHEN \(isRoot) AND \(hasNoTitle) THEN substr(preview, 1, 256) END" : "NULL"
        let topLevel = [
            fields.contains("non_top_level") ? "COALESCE(non_top_level, 0) = 0" : "1",
            fields.contains("nesting_depth") ? "COALESCE(nesting_depth, 0) = 0" : "1",
            fields.contains("spawner_conversation_id") ? "COALESCE(spawner_conversation_id, '') = ''" : "1"
        ].joined(separator: " AND ")
        let sql = """
            SELECT conversation_id, parent_conversation_id, status, not_fully_idle,
                   COALESCE(unixepoch(last_modified_time, 'subsec'), unixepoch(last_modified_time)) AS updated,
                   CASE WHEN \(isRoot) THEN \(title) END, step_count, \(initial)
            FROM conversation_summaries
            WHERE killed = 0 AND (COALESCE(parent_conversation_id, '') <> '' OR (\(topLevel)))
              AND ((step_count > 0 AND updated > ? AND updated >= ? AND updated <= ?)
                OR (step_count = 0 AND status IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_IN_PROGRESS')))
            ORDER BY (\(isRoot)) DESC, (step_count > 0) DESC,
                     status IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_IN_PROGRESS') DESC,
                     updated DESC, conversation_id LIMIT 128
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let query = statement
        else { return unavailable }
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 1, now.addingTimeInterval(-SessionActivityMainSession.inactivityLimit).timeIntervalSince1970)
        sqlite3_bind_double(query, 2, since.timeIntervalSince1970)
        sqlite3_bind_double(query, 3, now.timeIntervalSince1970)
        func text(_ index: Int32, limit: Int32 = 96) -> String {
            guard let bytes = sqlite3_column_text(query, index), sqlite3_column_bytes(query, index) <= limit else { return "" }
            return String(cString: bytes)
        }
        struct Row {
            let id: String
            let parent: String
            let status: SessionActivityStatus
            let updated: Date
            let title: String?
        }
        var rows: [Row] = []
        var seen = Set<String>()
        while true {
            if Task.isCancelled { return unavailable }
            let code = sqlite3_step(query)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { return unavailable }
            let id = text(0), parent = text(1)
            guard UUID(uuidString: id) != nil, seen.insert(id).inserted,
                  sqlite3_column_bytes(query, 1) == 0 || UUID(uuidString: parent) != nil else { continue }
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
            if updated.timeIntervalSince1970 <= 0 || sqlite3_column_type(query, 4) == SQLITE_NULL {
                guard sqlite3_column_int(query, 6) == 0, status == .working,
                      let url = AntigravityTranscript.file(home: root, session: id),
                      let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      (values.fileSize ?? 0) > 0, let modified = values.contentModificationDate else { continue }
                updated = modified
            }
            guard updated >= since, SessionActivityMainSession.isRecent(updated, at: reference ?? Date()) else { continue }
            let name = SessionActivityMetadataSanitizer.text(text(5, limit: 4096)) ?? initialName(text(7, limit: 1024))
            rows.append(Row(id: id, parent: parent, status: status, updated: updated, title: name))
        }
        // Discard a closed-file read if the writer reopened or replaced the database mid-query.
        if !hasWAL {
            guard DatabaseStamp(url) == stamp, !FileManager.default.fileExists(atPath: wal.path),
                  !FileManager.default.fileExists(atPath: url.path + "-journal") else { return unavailable }
        }
        let index = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        // An expired, missing or out-of-scope parent never turns a child into a main session.
        var children: [String: [Row]] = [:]
        for row in rows {
            var ancestor = row
            var visited = Set<String>()
            while let parent = index[ancestor.parent], visited.insert(ancestor.id).inserted {
                ancestor = parent
            }
            if ancestor.id != row.id, ancestor.parent.isEmpty {
                children[ancestor.id, default: []].append(row)
            }
        }
        let sessions = rows.filter { $0.parent.isEmpty }.map { row in
            let model = AntigravityTranscript.lastModel(home: root, session: row.id)
            let descendants = children[row.id] ?? []
            let agents = descendants.map { child in
                SessionActivityAgent(threadID: child.id, parentThreadID: child.parent, taskName: "Gemini 에이전트",
                                     status: child.status, model: AntigravityTranscript.lastModel(home: root, session: child.id))
            }
            return SessionActivityMainSession(threadID: row.id, source: .cli, taskName: row.title ?? "Antigravity CLI",
                                              status: agents.contains { $0.status == .working } ? .working : row.status,
                                              agents: agents, lastActivityAt: row.updated, model: model)
        }
        return SessionActivitySnapshot(accountID: accountID, state: .available,
                                       sessions: SessionActivityMainSession.ordered(sessions), source: .cli)
    }
}
