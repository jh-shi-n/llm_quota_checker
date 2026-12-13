import QuotaCore
// 목적: 연결별 정상 할당량과 관측 근거의 SQLite 저장·이관·복원
import Foundation
import SQLite3

/// 토큰 DB의 별도 테이블에 보관하는 할당량 캐시
package final class SQLiteQuotaSnapshotStore: QuotaSnapshotRepository {
    private let databaseURL: URL
    private let bootstrap: AppDatabase?
    package static let lifetime: TimeInterval = 14 * 24 * 60 * 60

    /// 기존 토큰 DB 또는 테스트용 DB 연결
    package init(databaseURL: URL) { self.databaseURL = databaseURL; bootstrap = nil }

    package init(database: AppDatabase) {
        databaseURL = database.url
        bootstrap = database
    }

    /// 연결 수명과 스키마 보장 및 SQL 실패 전달
    package func configure(slots: [Slot]) { bootstrap?.configure(slots: slots) }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try bootstrap?.prepare()
        try PrivateSQLiteFiles.prepare(databaseURL)
        var pointer: OpaquePointer?
        let code = sqlite3_open_v2(databaseURL.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let db = pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_close(db); try? PrivateSQLiteFiles.secureExisting(databaseURL) }
        sqlite3_busy_timeout(db, 250)
        try execute(db, "CREATE TABLE IF NOT EXISTS quota_snapshots (connection_id TEXT PRIMARY KEY, snapshot BLOB NOT NULL, observed_at REAL NOT NULL, expires_at REAL NOT NULL)")
        return try body(db)
    }

    /// SQL 실행 결과의 오류 변환
    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    /// 하나 이상의 경로를 같은 트랜잭션으로 이관·갱신
    package func save(_ snapshots: [String: StoredQuota], now: Date = Date()) throws {
        try withDatabase { db in
            try execute(db, "BEGIN IMMEDIATE")
            defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            for (path, snapshot) in snapshots {
                var payload = snapshot
                if bootstrap != nil {
                    payload.primaryResetEvidence = nil
                    payload.secondaryResetEvidence = nil
                    payload.modelResetEvidence = nil
                }
                let data = try JSONEncoder().encode(payload)
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO quota_snapshots VALUES (?, ?, ?, ?)", -1, &statement, nil) == SQLITE_OK,
                      let statement else { throw CocoaError(.fileWriteUnknown) }
                defer { sqlite3_finalize(statement) }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                let pathCode = path.withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) }
                let dataCode = data.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(data.count), transient) }
                let updated = snapshot.lastUpdated ?? now
                guard pathCode == SQLITE_OK, dataCode == SQLITE_OK,
                      sqlite3_bind_double(statement, 3, updated.timeIntervalSince1970) == SQLITE_OK,
                      sqlite3_bind_double(statement, 4, updated.addingTimeInterval(Self.lifetime).timeIntervalSince1970) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
                if bootstrap != nil {
                    try saveEvidence(db, key: path, snapshot: snapshot, now: now)
                }
            }
            try execute(db, "COMMIT")
        }
    }

    private func saveEvidence(_ db: OpaquePointer, key: String, snapshot: StoredQuota, now: Date) throws {
        var delete: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM reset_evidence WHERE connection_id=?", -1, &delete, nil) == SQLITE_OK,
              let delete else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(delete) }
        guard sqlite3_bind_text(delete, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
              sqlite3_step(delete) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        var records = [("primary", snapshot.primaryResetEvidence), ("secondary", snapshot.secondaryResetEvidence)]
        for model in snapshot.additionalWindows ?? [] where model.kind == .model {
            guard !model.id.isEmpty, model.id != "primary", model.id != "secondary" else { continue }
            var evidence = snapshot.modelResetEvidence?[model.id]
            if snapshot.provider?.capabilities.resetClock == .fixed, let observed = snapshot.lastUpdated, let reset = model.resetAt {
                evidence = ResetTimeEvidence(resetAt: reset, observedAt: observed)
            }
            if evidence?.matches(model.resetAt, now: now) == true { records.append((model.id, evidence)) }
        }
        for (period, evidence) in records {
            guard let evidence, evidence.resetAt > now else { continue }
            let sql = "INSERT OR REPLACE INTO reset_evidence VALUES(?,?,?,?)"
            var query: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else { throw CocoaError(.fileWriteUnknown) }
            defer { sqlite3_finalize(query) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(query, 1, key, -1, transient) == SQLITE_OK,
                  sqlite3_bind_text(query, 2, period, -1, transient) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            sqlite3_bind_double(query, 3, evidence.resetAt.timeIntervalSince1970)
            sqlite3_bind_double(query, 4, evidence.observedAt.timeIntervalSince1970)
            guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// 바깥 SELECT가 유지하는 동일 읽기 트랜잭션에서 조회한다.
    /// 이전 버전에서 복사한 JSON은 최초 갱신까지 내장 근거를 보존한다.
    private func restoreEvidence(_ db: OpaquePointer, key: String, snapshot: inout StoredQuota, now: Date) throws {
        var statement: OpaquePointer?
        let sql = "SELECT window_id, reset_at, observed_at FROM reset_evidence WHERE connection_id=?"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            defer { code = sqlite3_step(statement) }
            guard let window = sqlite3_column_text(statement, 0) else { throw CocoaError(.fileReadCorruptFile) }
            let id = String(cString: window)
            let evidence = ResetTimeEvidence(resetAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                                             observedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)))
            switch id {
            case "primary":
                if evidence.matches(snapshot.resetAt, now: now) { snapshot.primaryResetEvidence = evidence }
            case "secondary":
                if evidence.matches(snapshot.secondaryResetAt, now: now) { snapshot.secondaryResetEvidence = evidence }
            default:
                let model = snapshot.additionalWindows?.first { $0.kind == .model && $0.id == id }
                guard evidence.matches(model?.resetAt, now: now) else { continue }
                if snapshot.modelResetEvidence == nil { snapshot.modelResetEvidence = [:] }
                snapshot.modelResetEvidence?[id] = evidence
            }
        }
        guard code == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
    }

    /// 만료 이전 캐시의 연결별 복원
    package func load(now: Date = Date()) throws -> [String: StoredQuota] {
        try withDatabase { db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT connection_id, snapshot FROM quota_snapshots WHERE expires_at > ?", -1, &statement, nil) == SQLITE_OK,
                  let statement else { throw CocoaError(.fileReadUnknown) }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_double(statement, 1, now.timeIntervalSince1970)
            var values: [String: StoredQuota] = [:]
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW {
                guard let path = sqlite3_column_text(statement, 0), let blob = sqlite3_column_blob(statement, 1) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 1)))
                let key = String(cString: path)
                var snapshot = try JSONDecoder().decode(StoredQuota.self, from: data)
                if bootstrap != nil { try restoreEvidence(db, key: key, snapshot: &snapshot, now: now) }
                values[key] = snapshot
                code = sqlite3_step(statement)
            }
            guard code == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
            return values
        }
    }

    /// 만료·미등록 경로 제거 및 최신 64행 유지; 실패 시 다음 주기에 재시도
    package func cleanup(registeredPaths: Set<String>, now: Date = Date()) throws {
        try withDatabase { db in
            try execute(db, "BEGIN IMMEDIATE")
            defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT connection_id FROM quota_snapshots", -1, &statement, nil) == SQLITE_OK,
                  let statement else { throw CocoaError(.fileReadUnknown) }
            var removed: [String] = []
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW {
                if let raw = sqlite3_column_text(statement, 0) {
                    let path = String(cString: raw)
                    if !registeredPaths.contains(path) { removed.append(path) }
                }
                code = sqlite3_step(statement)
            }
            sqlite3_finalize(statement)
            guard code == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
            for path in removed {
                var deletion: OpaquePointer?
                guard sqlite3_prepare_v2(db, "DELETE FROM quota_snapshots WHERE connection_id = ?", -1, &deletion, nil) == SQLITE_OK,
                      let deletion else { throw CocoaError(.fileWriteUnknown) }
                defer { sqlite3_finalize(deletion) }
                let bound = path.withCString { sqlite3_bind_text(deletion, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                guard bound == SQLITE_OK, sqlite3_step(deletion) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
            // 유한한 기준 시각만 SQL 조건으로 사용
            guard now.timeIntervalSince1970.isFinite else { throw CocoaError(.fileWriteInvalidFileName) }
            if bootstrap != nil {
                try execute(db, "DELETE FROM reset_evidence WHERE reset_at <= \(now.timeIntervalSince1970)")
            }
            try execute(db, "DELETE FROM quota_snapshots WHERE expires_at <= \(now.timeIntervalSince1970)")
            try execute(db, "DELETE FROM quota_snapshots WHERE connection_id IN (SELECT connection_id FROM quota_snapshots ORDER BY observed_at DESC, connection_id ASC LIMIT -1 OFFSET 64)")
            try execute(db, "COMMIT")
        }
    }

    /// 명시적으로 제거한 경로의 캐시 삭제
    package func remove(path: String) throws {
        try withDatabase { db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM quota_snapshots WHERE connection_id = ?", -1, &statement, nil) == SQLITE_OK,
                  let statement else { throw CocoaError(.fileWriteUnknown) }
            defer { sqlite3_finalize(statement) }
            let code = path.withCString { sqlite3_bind_text(statement, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            guard code == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
