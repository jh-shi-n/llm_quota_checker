import Foundation
import QuotaCore
import SQLite3

/// One reader per registered slot. Only complete rows and numeric evidence survive a refresh.
package actor AccountRolloutReader {
    private struct Cursor {
        var inode: UInt64
        var modified: Date
        var size: UInt64
        var offset: UInt64 = 0
        var state = TokenRolloutAccumulator()
    }

    private var cursors: [URL: Cursor] = [:]
    private struct Stamp: Equatable {
        let inode: UInt64
        let modified: Date
        let size: UInt64
    }
    private var excluded: [URL: Stamp] = [:]
    private var foreign: [URL: Stamp] = [:]
    private var scope: String?
    private var ticket = UUID()
    private let provider: LocalTokenUsageProvider
    private let calendar = AccountTokenUsage.reportingCalendar

    package init(maxReadBytes: Int = LocalTokenUsageProvider.defaultMaximumReadBytes) {
        provider = LocalTokenUsageProvider(calendar: AccountTokenUsage.reportingCalendar,
                                           maxReadBytes: maxReadBytes, historyDayCount: 1)
    }

    // Most rollout bytes are unrelated tool and message records. Only decode counter rows.
    private static let markers = ["token_count", "token_usage_record", "session_meta", "history_base",
                                  "token-count", "token-usage-record", "session-meta"].map { Data($0.utf8) }
    private static func isEvidence(_ line: Data) -> Bool {
        markers.contains { line.range(of: $0) != nil }
    }

    package func read(home: URL, owner: String, now: Date = Date(), switchedAt: Date? = nil) async -> TokenUsageSnapshot {
        let id = UUID()
        ticket = id
        if owner != scope { cursors.removeAll(); excluded.removeAll(); foreign.removeAll(); scope = owner }
        let start = calendar.startOfDay(for: now)
        let directory = home.appendingPathComponent("sessions", isDirectory: true)
        let manager = FileManager.default
        let scan = provider.rolloutCandidates(in: directory, referenceDate: now, fileManager: manager)
        func failed(_ reason: TokenUsageSnapshotError) -> TokenUsageSnapshot {
            provider.aggregator.emptySnapshot(generatedAt: now, availability: .unavailable, error: reason)
        }
        if let error = scan.error { return failed(error) }
        guard provider.maxReadBytes > 0 else { return failed(.readLimitExceeded) }
        let index = SessionIndex(home: home)
        var ignored: [URL: Stamp] = [:]
        var foreignFiles: [URL: Stamp] = [:]
        var seen = LocalSessionDeduplicator()
        var valid: [TokenRolloutEvidence] = []
        var pending: [URL: Cursor] = [:]
        var budget = provider.maxReadBytes
        var unverified = false
        do {
            for file in scan.files {
                try Task.checkCancellation()
                guard seen.insert(file: file.url) else { continue }
                let attributes = try manager.attributesOfItem(atPath: file.url.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let inode = attributes[.systemFileNumber] as? UInt64,
                      let size = attributes[.size] as? UInt64,
                      let date = attributes[.modificationDate] as? Date else { return failed(.rolloutReadFailed) }
                let stamp = Stamp(inode: inode, modified: date, size: size)
                if foreign[file.url] == stamp {
                    foreignFiles[file.url] = stamp
                    continue
                }
                if excluded[file.url] == stamp {
                    ignored[file.url] = stamp
                    unverified = true
                    continue
                }
                let metadata = index?.lookup(file.url)
                if let key = metadata?.owner, key != owner { continue }
                var cursor = Cursor(inode: inode, modified: date, size: size)
                if let old = cursors[file.url], old.inode == inode, size >= old.size,
                   size > old.size || old.modified == date {
                    cursor = old
                    cursor.modified = date
                    cursor.size = size
                    cursor.state.retain(from: start, calendar: calendar)
                }
                if cursor.offset < size {
                    let handle = try FileHandle(forReadingFrom: file.url)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: cursor.offset)
                    var position = cursor.offset
                    var line = Data()
                    var oversized = false
                    while position < size {
                        try Task.checkCancellation()
                        if budget == 0 {
                            await Task.yield()
                            guard ticket == id, !Task.isCancelled else { return failed(.cancelled) }
                            budget = provider.maxReadBytes
                        }
                        let length = min(65536, budget, Int(size - position))
                        guard let bytes = try handle.read(upToCount: length), !bytes.isEmpty else {
                            return failed(.rolloutReadFailed)
                        }
                        budget -= bytes.count
                        var lower = bytes.startIndex
                        while lower < bytes.endIndex {
                            let newline = bytes[lower...].firstIndex(of: 10)
                            let end = newline ?? bytes.endIndex
                            if !oversized && line.count + end - lower <= provider.maxLineBytes {
                                line.append(bytes[lower..<end])
                            } else { oversized = true }
                            guard newline != nil else { break }
                            if !oversized && Self.isEvidence(line) {
                                autoreleasepool {
                                    provider.accumulate(Array(line), state: &cursor.state,
                                                        directoryDate: file.directoryDate, retainingFrom: start)
                                }
                            }
                            line.removeAll(keepingCapacity: true)
                            oversized = false
                            lower = end + 1
                            cursor.offset = position + UInt64(lower - bytes.startIndex)
                        }
                        position += UInt64(bytes.count)
                    }
                    let after = try manager.attributesOfItem(atPath: file.url.path)
                    guard after[.systemFileNumber] as? UInt64 == inode, let newSize = after[.size] as? UInt64,
                          newSize > size || (newSize == size && after[.modificationDate] as? Date == date)
                    else { return failed(.superseded) }
                }
                let state = cursor.state
                guard !state.ambiguousOwner, let key = state.ownerKey, state.sessionIDs.count == 1,
                      metadata.map({ state.sessionIDs.contains($0.id) }) ?? true,
                      state.responseThreadIDs.isSubset(of: state.sessionIDs) else {
                    ignored[file.url] = stamp
                    unverified = true
                    continue
                }
                guard key == owner else {
                    foreignFiles[file.url] = stamp
                    continue
                }
                if let switchedAt, date >= switchedAt,
                   (attributes[.creationDate] as? Date ?? .distantPast) < switchedAt {
                    unverified = true
                    continue
                }
                pending[file.url] = cursor
                valid.append(.init(url: file.url, state: state))
            }
        } catch { return failed(Task.isCancelled ? .cancelled : .rolloutReadFailed) }
        guard ticket == id, !Task.isCancelled else { return failed(.cancelled) }
        foreign = foreignFiles
        excluded = ignored
        cursors = pending
        if valid.isEmpty && unverified { return failed(.ownerUnverified) }
        let points = provider.reconciledDailyPoints(valid, generatedAt: now)
        let result = provider.aggregator.aggregate(dailyPoints: points, generatedAt: now)
        let dates = Set(valid.flatMap { $0.state.coverageDays }).filter { $0 >= start }
        return TokenUsageSnapshot(generatedAt: now, dailyPoints: result.dailyPoints, today: result.today,
            last7Days: result.last7Days, last30Days: result.last30Days, totalSessions: result.totalSessions,
            averageTokensPerSession: result.averageTokensPerSession, availability: result.availability,
            error: unverified ? .ownerUnverified : nil, recordedDates: dates.sorted())
    }
}

/// One bounded read per candidate. No titles, previews or message fields are selected.
private final class SessionIndex {
    private var db: OpaquePointer?
    private var statement: OpaquePointer?

    init?(home: URL) {
        let url = home.appendingPathComponent("state_5.sqlite")
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              sqlite3_busy_timeout(db, 100) == SQLITE_OK,
              sqlite3_prepare_v2(db, "SELECT id,creator_user_id,creator_account_id FROM threads WHERE rollout_path=? LIMIT 2",
                                 -1, &statement, nil) == SQLITE_OK else { return nil }
    }

    deinit {
        sqlite3_finalize(statement)
        sqlite3_close(db)
    }

    func lookup(_ url: URL) -> (id: String, owner: String?)? {
        guard let statement else { return nil }
        defer { sqlite3_reset(statement) }
        guard sqlite3_bind_text(statement, 1, url.path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        func field(_ i: Int32) -> String? {
            sqlite3_column_text(statement, i).map { String(cString: $0) }
        }
        let id = field(0) ?? ""
        let key = SessionOwner.key(user: field(1), workspace: field(2))
        guard sqlite3_step(statement) == SQLITE_DONE else { return ("", nil) }
        return (id, key)
    }
}
