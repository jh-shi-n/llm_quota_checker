import CryptoKit
import Foundation
import QuotaCore
import SQLite3

/// Only intervals bracketed by two matching observations can contribute to a login.
package struct LocalUsageScope: Sendable, Equatable {
    package enum Attribution { case current, other, unknown }
    struct Interval: Codable, Equatable, Sendable {
        let owner: Data
        let start: Date
        var end: Date
    }
    let owner: Data
    let intervals: [Interval]

    package func attribution(at date: Date, through end: Date? = nil) -> Attribution {
        let index = intervals.partitioningIndex(after: date)
        guard index > 0 else { return .unknown }
        let interval = intervals[index - 1]
        guard interval.end > interval.start, interval.end >= (end ?? date) else { return .unknown }
        return interval.owner == owner ? .current : .other
    }
}

private extension Array where Element == LocalUsageScope.Interval {
    func partitioningIndex(after date: Date) -> Int {
        var lower = 0, upper = count
        while lower < upper {
            let middle = (lower + upper) / 2
            if self[middle].start <= date { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }
}

/// One process-local continuity marker per connection. Never extend a range across a relaunch.
package actor LocalUsageHistory {
    private let database: AppDatabase
    private let store: SQLiteAccountTokenUsageStore
    private var active = [UUID: LocalUsageScope.Interval]()

    package init(database: AppDatabase) {
        self.database = database
        store = SQLiteAccountTokenUsageStore(database: database)
    }

    package func interrupt(_ config: AccountConfig) {
        if let id = config.connectionID { active[id] = nil }
    }

    package func observe(_ config: AccountConfig, identity: String, now: Date = Date()) throws -> LocalUsageScope {
        guard let id = config.connectionID, database.contains(id), !identity.isEmpty,
              now.timeIntervalSince1970.isFinite else { throw CancellationError() }
        let previous = active.removeValue(forKey: id)
        try Task.checkCancellation()
        let owner = Data(SHA256.hash(data: Data([id.uuidString, config.provider.rawValue, identity].joined(separator: "\n").utf8)))
        let key = id.uuidString
        return try store.withDatabase { db in
            guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            guard database.contains(id) else { throw CancellationError() }
            var ranges = try store.statement(db, "SELECT intervals FROM usage_intervals WHERE connection_id=?", home: key) { stmt -> [LocalUsageScope.Interval] in
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { return [] }
                guard step == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0),
                      (1...1_048_576).contains(sqlite3_column_bytes(stmt, 0)) else { throw CocoaError(.fileReadCorruptFile) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                return try JSONDecoder().decode([LocalUsageScope.Interval].self, from: data)
            }
            let cutoff = TokenUsageOptions().cutoff(at: now, calendar: AccountTokenUsage.reportingCalendar)
            ranges.removeAll { $0.end < cutoff }
            if let last = ranges.last, last.end > now {
                // Two logins may now share the same wall-clock timestamps. Keep the high-water
                // mark across restarts, discard overlapping ranges and resume without bridging.
                ranges.removeAll { $0.end >= now }
                ranges.append(.init(owner: owner, start: last.end, end: last.end))
            } else if let last = ranges.last, last == previous, last.owner == owner, now.timeIntervalSince(last.end) <= 900 {
                ranges[ranges.count - 1].end = now
            } else {
                if let last = ranges.last, last.start == last.end { ranges.removeLast() }
                ranges.append(.init(owner: owner, start: now, end: now))
            }
            if ranges.count > 4096 { ranges.removeFirst(ranges.count - 4096) }
            let data = try JSONEncoder().encode(ranges)
            try Task.checkCancellation()
            try store.statement(db, "INSERT OR REPLACE INTO usage_intervals VALUES (?,?)", home: key) { stmt in
                let bound = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(data.count),
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                guard bound == SQLITE_OK, sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            if ranges.last?.end == now { active[id] = ranges.last }
            return LocalUsageScope(owner: owner, intervals: ranges)
        }
    }
}
