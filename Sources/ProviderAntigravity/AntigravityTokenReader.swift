import Foundation
import QuotaCore
import QuotaInfrastructure

/// Decode only metadata. The full and short transcripts normally mirror the same model steps.
enum AntigravityTranscript {
    struct Step: Decodable {
        let source: String?
        let status: String?
        let model: String?
        let step_index: Int?
        let created_at: String?
        let input_tokens: Int64?
        let output_tokens: Int64?
        let total_tokens: Int64?

        var geminiModel: String? {
            guard source == "MODEL", let model, model.lowercased().hasPrefix("gemini-"),
                  SessionActivityMetadataSanitizer.modelIdentifier(model) != nil else { return nil }
            return model
        }
    }

    static func file(home: URL, session: String, preferNonempty: Bool = false) -> URL? {
        guard UUID(uuidString: session) != nil else { return nil }
        let root = home.resolvingSymlinksInPath().standardizedFileURL
        let directory = root.appendingPathComponent("brain/\(session)/.system_generated/logs")
        // Both files carry the same counters. Prefer the smaller file without full tool output.
        for name in ["transcript.jsonl", "transcript_full.jsonl"] {
            let url = directory.appendingPathComponent(name)
            guard let metadata = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  !preferNonempty || metadata.fileSize != 0,
                  metadata.isRegularFile == true, metadata.isSymbolicLink != true,
                  url.resolvingSymlinksInPath().path == url.path else { continue }
            return url
        }
        return nil
    }

    static func lastModel(home: URL, session: String) -> String? {
        guard let url = file(home: home, session: session),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            let length = try handle.seekToEnd()
            let count = min(length, 128 * 1024)
            try handle.seek(toOffset: length - count)
            guard let tail = try handle.read(upToCount: Int(count)) else { return nil }
            let decoder = JSONDecoder()
            for line in tail.split(separator: 10).reversed() {
                if let step = try? decoder.decode(Step.self, from: line), step.source == "MODEL" {
                    return step.geminiModel
                }
            }
        } catch { return nil }
        return nil
    }
}

actor AntigravityTokenReader {
    private struct Entry {
        let size: Int
        let modified: Date
        let fileID: UInt64
        let result: Scan
    }
    private struct Scan {
        var events = [(Date, Int64)]()
        var partial = false
        var nextTimestamp: Date?
    }
    private var files = [URL: Entry]()
    private var owner: AntigravityLocalData.Scope?
    private let maximumBytes: Int
    private let maximumFiles: Int
    private let maximumLine: Int
    private static let invalid = CodexQuotaServiceError.malformedResponse("Invalid Gemini token record")
    private let decoder = JSONDecoder()
    private let basic = ISO8601DateFormatter()
    private let fractional: ISO8601DateFormatter = {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return value
    }()

    init(maximumBytes: Int = 256 * 1024 * 1024, maximumFiles: Int = 4096, maximumLine: Int = 8 * 1024 * 1024) {
        self.maximumBytes = maximumBytes
        self.maximumFiles = maximumFiles
        self.maximumLine = maximumLine
    }

    func snapshot(home: URL, email: String, since: Date, now: Date = Date(),
                  attribution: LocalUsageScope? = nil) throws -> AccountTokenUsage {
        try Task.checkCancellation()
        let scope = AntigravityLocalData.Scope(email: email, since: since)
        if owner != scope { files.removeAll(); owner = scope }
        guard home.isFileURL else { throw Self.invalid }
        let root = home.resolvingSymlinksInPath().standardizedFileURL
        let brain = root.appendingPathComponent("brain")
        let calendar = AccountTokenUsage.reportingCalendar
        let cutoff = TokenUsageOptions().cutoff(at: now, calendar: calendar)
        var daily = [String: Int64]()
        var unknown: Int64 = 0
        var current = [URL: Entry]()
        var budget = maximumBytes
        var partial = false
        if FileManager.default.fileExists(atPath: brain.path) {
            guard brain.resolvingSymlinksInPath().path == brain.path else { throw Self.invalid }
            let folders = try FileManager.default.contentsOfDirectory(at: brain, includingPropertiesForKeys: nil,
                                                                       options: [.skipsHiddenFiles])
            let candidates = try folders.compactMap { folder -> (URL, Date, Int, UInt64)? in
                try Task.checkCancellation()
                guard let url = AntigravityTranscript.file(home: root, session: folder.lastPathComponent, preferNonempty: true)
                else { return nil }
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let size = (attrs[.size] as? NSNumber)?.intValue,
                      let modified = attrs[.modificationDate] as? Date,
                      let fileID = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
                      attrs[.type] as? FileAttributeType == .typeRegular, size >= 0 else { partial = true; return nil }
                return modified >= max(cutoff, since) ? (url, modified, size, fileID) : nil
            }.sorted { $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1 }
            for (url, modified, size, fileID) in candidates {
                try Task.checkCancellation()
                guard current.count < maximumFiles else { partial = true; break }
                let entry: Entry
                if let old = files[url], old.modified == modified, old.size == size, old.fileID == fileID,
                   old.result.nextTimestamp.map({ $0 > now }) ?? true {
                    entry = old
                } else {
                    guard size <= budget else { partial = true; continue }
                    budget -= size
                    do {
                        let result = try read(url, size: size, from: max(cutoff, since), now: now)
                        entry = Entry(size: size, modified: modified, fileID: fileID, result: result)
                    } catch is CancellationError { throw CancellationError() }
                    catch { partial = true; continue }
                }
                current[url] = entry
                partial = partial || entry.result.partial
                for (stamp, count) in entry.result.events where stamp >= cutoff {
                    let day = AccountUsageCalendar.label(stamp)
                    switch attribution?.attribution(at: stamp) ?? .current {
                    case .current: daily[day] = try sum(daily[day] ?? 0, count)
                    case .other: break
                    case .unknown: unknown = try sum(unknown, count)
                    }
                }
            }
        }
        try Task.checkCancellation()
        // A genuine zero is valid. Never present an incomplete all-zero scan as an empty account.
        guard !partial || unknown > 0 || daily.values.contains(where: { $0 > 0 }) else { throw Self.invalid }
        var summary = [String: CodexJSONValue]()
        if let peak = daily.values.max() {
            summary["lifetimeTokens"] = .number(Double(try daily.values.reduce(0, sum)))
            summary["peakDailyTokens"] = .number(Double(peak))
        }
        var snapshot = try AccountTokenUsage(result: .object([
            "summary": .object(summary),
            "dailyUsageBuckets": .array(daily.map { day, count in
                .object(["startDate": .string(day), "tokens": .number(Double(count))])
            })
        ]), fetchedAt: now, accountEmail: email, source: .antigravityLocal, isPartial: partial)
        if attribution != nil { snapshot.unclassifiedTokens = unknown }
        files = current
        return snapshot
    }

    private func read(_ url: URL, size: Int, from: Date, now: Date) throws -> Scan {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var steps: [Int: (Date, Int64)] = [:]
        var remaining = size
        var line = Data()
        var result = Scan()
        var skipping = false
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: min(65_536, remaining)), !chunk.isEmpty else { throw Self.invalid }
            remaining -= chunk.count
            var cursor = chunk.startIndex
            while cursor < chunk.endIndex {
                let newline = chunk[cursor...].firstIndex(of: 10) ?? chunk.endIndex
                if skipping || line.count + (newline - cursor) > maximumLine {
                    result.partial = true
                    skipping = newline == chunk.endIndex
                    line.removeAll(keepingCapacity: true)
                    cursor = newline + 1
                    continue
                }
                line.append(chunk[cursor..<newline])
                cursor = newline + 1
                guard newline < chunk.endIndex, !line.isEmpty else { continue }
                defer { line.removeAll(keepingCapacity: true) }
                guard line.range(of: Data("_tokens\"".utf8)) != nil else { continue }
                guard let step = try? decoder.decode(AntigravityTranscript.Step.self, from: line) else {
                    result.partial = true
                    continue
                }
                guard step.status == "DONE", step.geminiModel != nil,
                      step.total_tokens != nil || step.input_tokens != nil || step.output_tokens != nil else { continue }
                guard let index = step.step_index, index >= 0,
                      let stamp = step.created_at, let date = basic.date(from: stamp) ?? fractional.date(from: stamp)
                else { result.partial = true; continue }
                guard date >= from else { continue }
                if date > now {
                    result.nextTimestamp = min(date, result.nextTimestamp ?? date)
                    continue
                }
                let count: Int64?
                if let total = step.total_tokens {
                    count = try? sum(0, total)
                } else {
                    // Thinking is already in output and cache reads are included in input.
                    count = try? sum(step.input_tokens ?? 0, step.output_tokens ?? 0)
                }
                guard let count else { result.partial = true; continue }
                steps[index] = (date, count)
            }
        }
        // Ignore an incomplete final line until a later refresh observes its terminating newline.
        result.events = Array(steps.values)
        return result
    }

    private func sum(_ left: Int64, _ right: Int64) throws -> Int64 {
        let maximum: Int64 = 9_007_199_254_740_991
        guard left >= 0, right >= 0, left <= maximum - right else { throw Self.invalid }
        return left + right
    }
}
