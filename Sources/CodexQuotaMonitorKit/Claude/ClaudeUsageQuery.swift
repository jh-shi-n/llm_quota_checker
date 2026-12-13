// 목적: 공식 /usage 명령을 통한 계정 사용량의 요청 시 갱신
// 이용처: Claude 계정 연결 확인·수동·주기 새로고침
// 사용방법: ClaudeUsageQuery.shared.refresh(home:cli:) 호출
// 실행 예시: try await ClaudeUsageQuery.shared.refresh(home: folder, cli: ClaudeCLI())
import Foundation

/// 같은 폴더의 동시 조회를 합치는 공식 CLI 조회 경계
public actor ClaudeUsageQuery {
    public static let shared = ClaudeUsageQuery()
    private var requests: [String: Task<ClaudeQuotaSnapshot, Error>] = [:]

    public func cancelAll() {
        for request in requests.values { request.cancel() }
    }

    /// 폴더별 요청 공유와 지연 결과 정리
    @discardableResult public func refresh(home: URL, cli: ClaudeCLI) async throws -> ClaudeQuotaSnapshot {
        try Task.checkCancellation()
        let key = home.resolvingSymlinksInPath().path
        if let request = requests[key] { return try await request.value }
        let logger = DiagnosticLogContext.logger
        let operationID = DiagnosticLogContext.operationID
        let request = Task.detached {
            try DiagnosticLogContext.$logger.withValue(logger) {
                try DiagnosticLogContext.$operationID.withValue(operationID) {
                    do {
                        let snapshot = try Self.run(home: home, cli: cli)
                        DiagnosticLogContext.record(.claudeUsageQueryFinished, fields: [.status: .identifier("normal")])
                        return snapshot
                    } catch {
                        let reason = (error as? ClaudeQuotaError).map { String(describing: $0) } ?? "unexpected"
                        DiagnosticLogContext.record(.claudeUsageQueryFinished, level: .error,
                            fields: [.status: .identifier("error"), .reason: .identifier(reason)])
                        throw error
                    }
                }
            }
        }
        requests[key] = request
        defer { requests[key] = nil }
        return try await request.value
    }

    /// 0턴·비용 0과 계정 일치 확인 후 앱 저장소에 전달할 스냅샷 반환
    static func run(home: URL, cli: ClaudeCLI, timeout: TimeInterval = 18) throws -> ClaudeQuotaSnapshot {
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
        guard try cli.authentication(home: home).identity == authentication.identity else { throw ClaudeQuotaError.loginRequired }
        if rates.isEmpty { return ClaudeQuotaSnapshot(identity: authentication.identity, windows: [:]) }
        let payload = try JSONSerialization.data(withJSONObject: ["rate_limits": rates])
        guard let snapshot = try ClaudeQuotaSnapshot.merging(input: payload, identity: authentication.identity, previous: nil, now: now) else { throw ClaudeQuotaError.invalidData }
        return snapshot
    }

    /// 공식 명령의 알려진 표시 형식만 파싱하고 제한·오래된 값·형식 변경 거절
    static func decode(text: String, now: Date) throws -> [String: [String: Double]] {
        let normalized = text.lowercased()
        if normalized.contains("rate limited") || normalized.contains("rate-limited") { throw ClaudeQuotaError.rateLimited }
        if normalized.contains("last-known") || normalized.contains("last known") || normalized.range(of: #"\bas\s+of\b"#, options: .regularExpression) != nil {
            throw ClaudeQuotaError.staleUsage
        }
        let pattern = #"(?im)^\s*(Current session|Current week \((?:all models|[A-Za-z0-9 ._-]{1,48})\)):\s*([0-9]+(?:\.[0-9]+)?)% used\s*[·•-]\s*resets\s+([^\n]+?)\s*\(([^)]+)\)\s*$"#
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
            guard result[key] == nil,
                  let percent = Double(string.substring(with: match.range(at: 2))), (0...100).contains(percent),
                  let zone = TimeZone(identifier: string.substring(with: match.range(at: 4))),
                  let reset = resetDate(string.substring(with: match.range(at: 3)), zone: zone, now: now),
                  reset.timeIntervalSince(now) <= (key == "five_hour" ? 6 * 3600 : 8 * 86400) else { throw ClaudeQuotaError.invalidData }
            if reset <= now { expired = true; continue }
            result[key] = ["used_percentage": percent, "resets_at": reset.timeIntervalSince1970]
        }
        if result.isEmpty && !expired && ["no usage limits", "no limits", "unlimited"].contains(normalized.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return [:]
        }
        guard !result.isEmpty else { throw expired ? ClaudeQuotaError.staleUsage : ClaudeQuotaError.liveQueryFailed }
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
