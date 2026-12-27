import QuotaCore
import QuotaInfrastructure
// 목적: 공식 /usage 명령을 통한 계정 사용량의 요청 시 갱신
// 이용처: Claude 계정 연결 확인·수동·주기 새로고침
// 사용방법: ClaudeUsageQuery().refresh(home:cli:) 호출
// 실행 예시: try await ClaudeUsageQuery().refresh(home: folder, cli: ClaudeCLI())
import Foundation

/// 같은 폴더의 동시 조회를 합치는 공식 CLI 조회 경계
public actor ClaudeUsageQuery {
    public init() {}
    struct VerifiedUsage: Sendable {
        let snapshot: ClaudeQuotaSnapshot
        let authentication: ClaudeAuthentication
    }

    private typealias Waiter = CheckedContinuation<VerifiedUsage, Error>
    private struct Request {
        let id: UUID
        let task: Task<VerifiedUsage, Error>
        var waiters: [UUID: Waiter]
    }

    private var requests: [String: Request] = [:]
    private var shuttingDown = false

    public func cancelAll() async {
        shuttingDown = true
        let pending = Array(requests.values)
        for request in pending { request.task.cancel() }
        for request in pending { _ = await request.task.result }
    }

    private func cancel(key: String, waiter: UUID) {
        guard let request = requests[key], let continuation = request.waiters[waiter] else { return }
        if request.waiters.count == 1 {
            // The last caller waits for process cleanup before returning.
            request.task.cancel()
        } else {
            requests[key]?.waiters[waiter] = nil
            continuation.resume(throwing: CancellationError())
        }
    }

    private func complete(key: String, id: UUID, result: Result<VerifiedUsage, Error>) {
        guard let request = requests[key], request.id == id else { return }
        requests[key] = nil
        for waiter in request.waiters.values { waiter.resume(with: result) }
    }

    @discardableResult public func refresh(home: URL, cli: ClaudeCLI) async throws -> ClaudeQuotaSnapshot {
        try await verifiedUsage(home: home, cli: cli).snapshot
    }

    func verifiedUsage(home: URL, cli: ClaudeCLI) async throws -> VerifiedUsage {
        try Task.checkCancellation()
        let key = home.resolvingSymlinksInPath().path
        let waiter = UUID()
        while let closing = requests[key], closing.task.isCancelled {
            let result = await closing.task.result
            complete(key: key, id: closing.id, result: result)
        }
        guard !shuttingDown else { throw CancellationError() }
        try Task.checkCancellation()
        let usage = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: Waiter) in
                if requests[key] != nil {
                    requests[key]?.waiters[waiter] = continuation
                    return
                }
                let id = UUID()
                let task = start(home: home, cli: cli)
                requests[key] = Request(id: id, task: task, waiters: [waiter: continuation])
                Task { complete(key: key, id: id, result: await task.result) }
            }
        } onCancel: {
            Task { await self.cancel(key: key, waiter: waiter) }
        }
        try Task.checkCancellation()
        return usage
    }

    private func start(home: URL, cli: ClaudeCLI) -> Task<VerifiedUsage, Error> {
        let logger = DiagnosticLogContext.logger
        let operationID = DiagnosticLogContext.operationID
        return Task.detached {
            try DiagnosticLogContext.$logger.withValue(logger) {
                try DiagnosticLogContext.$operationID.withValue(operationID) {
                    do {
                        let result = try Self.run(home: home, cli: cli)
                        DiagnosticLogContext.record(.claudeUsageQueryFinished, fields: [.status: .identifier("normal")])
                        return result
                    } catch {
                        let reason = (error as? ClaudeQuotaError).map { String(describing: $0) } ?? "unexpected"
                        DiagnosticLogContext.record(.claudeUsageQueryFinished, level: .error,
                            fields: [.status: .identifier("error"), .reason: .identifier(reason)])
                        throw error
                    }
                }
            }
        }
    }

    /// 0턴·비용 0과 계정 일치 확인 후 앱 저장소에 전달할 스냅샷 반환
    static func run(home: URL, cli: ClaudeCLI, timeout: TimeInterval = 18) throws -> VerifiedUsage {
        let authentication = try cli.authentication(home: home)
        guard authentication.supportsQuota else { throw ClaudeQuotaError.unsupportedAccount }
        let data = try cli.run(arguments: ["--print", "/usage", "--output-format", "json", "--no-session-persistence", "--tools", "", "--strict-mcp-config", "--setting-sources", "user"], home: home, limit: timeout)
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              envelope["is_error"] as? Bool != true,
              (envelope["num_turns"] as? Int) == 0,
              (envelope["total_cost_usd"] as? Double) == 0,
              let text = envelope["result"] as? String else { throw ClaudeQuotaError.liveQueryFailed }
        let now = Date()
        let rates = try decode(text: text, now: now)
        let verified = try cli.authentication(home: home)
        guard verified.identity == authentication.identity, verified.supportsQuota else { throw ClaudeQuotaError.loginRequired }
        var snapshot = ClaudeQuotaSnapshot(identity: verified.identity, windows: [:])
        let dated = rates.filter { $0.value["resets_at"] != nil }
        if !dated.isEmpty {
            let payload = try JSONSerialization.data(withJSONObject: ["rate_limits": dated])
            guard let merged = try ClaudeQuotaSnapshot.merging(input: payload, identity: verified.identity, previous: nil, now: now)
            else { throw ClaudeQuotaError.invalidData }
            snapshot = merged
        }
        for (key, rate) in rates where rate["resets_at"] == nil {
            if let percent = rate["used_percentage"] {
                snapshot.undatedWindows[key] = .init(usedPercentage: percent, observedAt: now)
            }
        }
        // A reported but unreadable window cannot establish a change in quota coverage.
        snapshot.ambiguousQuota = [("five_hour", "Current session"), ("seven_day", "Current week (all models)")]
            .contains { key, title in
                snapshot.windows[key] == nil && snapshot.undatedWindows[key] == nil
                    && text.localizedCaseInsensitiveContains(title)
            }
        return VerifiedUsage(snapshot: snapshot, authentication: verified)
    }

    /// 공식 명령의 알려진 표시 형식만 파싱하고 제한·오래된 값·형식 변경 거절
    static func decode(text: String, now: Date) throws -> [String: [String: Double]] {
        let normalized = text.lowercased()
        if normalized.contains("rate limited") || normalized.contains("rate-limited") { throw ClaudeQuotaError.rateLimited }
        if normalized.contains("last-known") || normalized.contains("last known") || normalized.range(of: #"\bas\s+of\b"#, options: .regularExpression) != nil {
            throw ClaudeQuotaError.staleUsage
        }
        // Claude Code 2.1.346 adds "1h 20m of 5h" or "day 3 of 7" before the reset.
        // Only accept a single progress field on the same line as the percentage.
        let separator = #"\h*[·•-]\h*"#
        let elapsed = #"(?:[0-9]{1,2}h(?:\h+[0-9]{1,2}m)?|<?[0-9]{1,2}m)\h+of\h+[0-9]{1,2}h"#
        let day = #"day\h+[0-9]{1,2}\h+of\h+[0-9]{1,2}"#
        let pattern = #"(?im)^\h*(Current session|Current week \((?:all models|[A-Za-z0-9 ._-]{1,48})\)):\h*([0-9]+(?:\.[0-9]+)?)% used"#
            + "(?:\(separator)(?:(?:\(elapsed)|\(day))\(separator))?"
            + #"resets\h+([^\r\n]+?)\h*\(([^)\r\n]+)\))?\h*$"#
        let expression = try NSRegularExpression(pattern: pattern)
        let string = text as NSString
        var result: [String: [String: Double]] = [:]
        var expired = false
        for match in expression.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            let title = string.substring(with: match.range(at: 1))
            let key: String
            switch title.lowercased() {
            case "current session": key = "five_hour"
            case "current week (all models)": key = "seven_day"
            default: key = "model:" + String(title.dropFirst("Current week (".count).dropLast())
            }
            let hasReset = match.range(at: 3).location != NSNotFound
            if !hasReset && key.hasPrefix("model:") { continue }
            guard result[key] == nil,
                  let percent = Double(string.substring(with: match.range(at: 2))), (0...100).contains(percent)
            else { throw ClaudeQuotaError.invalidData }
            guard hasReset else {
                result[key] = ["used_percentage": percent]
                continue
            }
            guard let zone = TimeZone(identifier: string.substring(with: match.range(at: 4))),
                  let reset = resetDate(string.substring(with: match.range(at: 3)), zone: zone, now: now),
                  reset.timeIntervalSince(now) <= (key == "five_hour" ? 6 * 3600 : 8 * 86400) else { throw ClaudeQuotaError.invalidData }
            if reset <= now { expired = true; continue }
            result[key] = ["used_percentage": percent, "resets_at": reset.timeIntervalSince1970]
        }
        if result.isEmpty && !expired && ["no usage limits", "no limits", "unlimited"].contains(normalized.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return [:]
        }
        guard !result.isEmpty else { throw expired ? ClaudeQuotaError.staleUsage : ClaudeQuotaError.unrecognizedUsage }
        return result
    }

    /// 연말 경계·표시 시간대와 분 생략을 고려한 서버 초기화 시각 변환
    /// CLI는 현재와 다른 연도의 시각에 연도를 붙이고(`Jan 1, 2027 at 1am`), 런타임에 따라 `at` 대신 쉼표를 사용
    private static func resetDate(_ text: String, zone: TimeZone, now: Date) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let year = calendar.component(.year, from: now)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        for format in ["MMM d, yyyy 'at' h:mma", "MMM d, yyyy 'at' ha", "MMM d, yyyy, h:mma", "MMM d, yyyy, ha"] {
            formatter.dateFormat = format
            if let value = formatter.date(from: text) { return value }
        }
        let undated = text.replacingOccurrences(of: #"^([A-Za-z]{3} \d{1,2}), "#, with: "$1 at ", options: .regularExpression)
        for format in ["MMM d 'at' h:mma yyyy", "MMM d 'at' ha yyyy"] {
            formatter.dateFormat = format
            if let value = formatter.date(from: undated + " \(year)") {
                if value < now, let next = formatter.date(from: undated + " \(year + 1)"),
                   next > now, next.timeIntervalSince(now) <= 8 * 86400 { return next }
                return value
            }
        }
        for format in ["h:mma", "ha"] {
            formatter.dateFormat = format
            if let time = formatter.date(from: text) {
                let parts = calendar.dateComponents([.hour, .minute], from: time)
                if let date = calendar.date(bySettingHour: parts.hour ?? 0, minute: parts.minute ?? 0, second: 0, of: now) {
                    return date
                }
            }
        }
        return nil
    }
}
