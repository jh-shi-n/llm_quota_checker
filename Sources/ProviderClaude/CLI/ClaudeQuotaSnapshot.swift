import QuotaCore
import QuotaInfrastructure
// Claude /usage 결과를 메모리에서 변환하고 이전 버전 스냅샷은 이관 시에만 읽습니다.
import Foundation
import CoreFoundation

/// 구간별 관측 시각·초기화 시각·사용률
public struct ClaudeQuotaWindow: Codable, Equatable, Sendable {
    public let usedPercentage: Double
    public let resetsAt: Date
    public let observedAt: Date
}

/// 대화·인증정보를 제외한 폴더별 계정 할당량
public struct ClaudeQuotaSnapshot: Codable, Equatable, Sendable {
    public let identity: String
    public var windows: [String: ClaudeQuotaWindow]

    /// /usage가 비율만 제공한 구간은 이번 조회에만 사용하고 레거시 파일에는 기록하지 않는다.
    struct UndatedWindow: Equatable, Sendable {
        let usedPercentage: Double
        let observedAt: Date
    }
    var undatedWindows: [String: UndatedWindow] = [:]
    var ambiguousQuota = false
    private enum CodingKeys: String, CodingKey { case identity, windows }

    /// 수집 파일을 선택 폴더 내부의 앱 전용 위치로 제한
    public static func directory(home: URL) -> URL { home.appendingPathComponent(".codex-quota-checker", isDirectory: true) }
    /// 폴더별 할당량 스냅샷 위치 반환
    public static func file(home: URL) -> URL { directory(home: home).appendingPathComponent("quota.json") }

    /// 파일 크기 제한 후 스냅샷 읽기
    public static func read(home: URL) throws -> Self? {
        let file = file(home: home)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
        guard (size?.intValue ?? 0) <= 65_536 else { throw ClaudeQuotaError.invalidData }
        guard let snapshot = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: file)) else { throw ClaudeQuotaError.invalidData }
        return snapshot
    }

    /// 독립 구간 누락 시 미만료 값·5시간 초기화 근거 보존, 잘못된 숫자·문맥 사용률 제외
    public static func merging(input: Data, identity: String, previous: Self?, now: Date = Date()) throws -> Self? {
        guard input.count <= 1_048_576,
              let payload = try JSONSerialization.jsonObject(with: input) as? [String: Any] else { throw ClaudeQuotaError.invalidData }
        guard let rates = payload["rate_limits"] as? [String: Any] else { return nil }
        var snapshot = Self(identity: identity, windows: previous?.identity == identity ? previous!.windows : [:])
        snapshot.windows = snapshot.windows.filter { $0.key == "five_hour" || $0.value.resetsAt > now }
        var received = false
        let models = rates.keys.filter { $0.hasPrefix("model:") && $0.count <= 54 }.sorted().prefix(8)
        for key in ["five_hour", "seven_day"] + models {
            guard let value = rates[key] as? [String: Any] else { continue }
            guard let percent = value["used_percentage"] as? NSNumber,
                  CFGetTypeID(percent) != CFBooleanGetTypeID(),
                  let reset = value["resets_at"] as? NSNumber,
                  CFGetTypeID(reset) != CFBooleanGetTypeID(),
                  percent.doubleValue.isFinite, (0...100).contains(percent.doubleValue),
                  reset.doubleValue.isFinite, reset.doubleValue > now.timeIntervalSince1970,
                  reset.doubleValue < now.addingTimeInterval(8 * 86400).timeIntervalSince1970 else { continue }
            if let existing = snapshot.windows[key], existing.observedAt > now { continue }
            snapshot.windows[key] = ClaudeQuotaWindow(usedPercentage: percent.doubleValue,
                resetsAt: Date(timeIntervalSince1970: reset.doubleValue), observedAt: now)
            received = true
        }
        return received ? snapshot : nil
    }
}

/// 공식 CLI 사용량 조회와 계정별 스냅샷 표시 서비스
public struct ClaudeQuotaService: Sendable {
    public let cli: ClaudeCLI

    /// CLI 실행 경계의 주입
    public let query: ClaudeUsageQuery
    public init(cli: ClaudeCLI = ClaudeCLI(), query: ClaudeUsageQuery = ClaudeUsageQuery()) {
        self.cli = cli
        self.query = query
    }

    /// 비용 없는 CLI 조회 후 스냅샷 반영 및 실패 시 마지막 확인값 표시
    public func state(for config: AccountConfig) async -> AccountSnapshot {
        guard config.isConfigured else { return .notConfigured(id: config.id) }
        do {
            let usage = try await query.verifiedUsage(home: config.home, cli: cli)
            try Task.checkCancellation()
            return stateSync(for: config, now: Date(), live: usage.snapshot, readLegacy: false,
                             verified: usage.authentication)
        } catch {
            if Task.isCancelled || error is CancellationError {
                return AccountSnapshot(id: config.id, status: .loading, provider: .claude)
            }
            let lookup = Task.detached { stateSync(for: config, readLegacy: false) }
            var state = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
            guard !Task.isCancelled else { return AccountSnapshot(id: config.id, status: .loading, provider: .claude) }
            if state.status == .normal {
                switch error as? ClaudeQuotaError {
                case .loginRequired: state.status = .loginRequired
                case .timeout: state.status = .timeout
                case .cliMissing: state.status = .codexNotFound
                default: state.status = .error
                }
                state.errorMessage = (error as? ClaudeQuotaError)?.errorDescription ?? "Claude - Usage query failed"
            }
            return state
        }
    }

    /// 계정 지문이 일치하는 유효 구간과 만료된 5시간 한도의 초기화 상태 표시
    public func stateSync(for config: AccountConfig, now: Date = Date(), live: ClaudeQuotaSnapshot? = nil, readLegacy: Bool = true) -> AccountSnapshot {
        stateSync(for: config, now: now, live: live, readLegacy: readLegacy, verified: nil)
    }

    private func stateSync(for config: AccountConfig, now: Date, live: ClaudeQuotaSnapshot?,
                           readLegacy: Bool, verified: ClaudeAuthentication?) -> AccountSnapshot {
        guard config.isConfigured else { return .notConfigured(id: config.id) }
        var state = AccountSnapshot(id: config.id, status: .normal, provider: .claude)
        do {
            let authentication = try verified ?? cli.authentication(home: config.home)
            state.email = authentication.email
            state.planType = authentication.subscriptionType
            state.loginExpiresAt = authentication.loginExpiresAt
            guard authentication.supportsQuota else { throw ClaudeQuotaError.unsupportedAccount }
            if authentication.orgId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                state.quotaOwnerID = authentication.identity
            }
            if let live, live.identity != authentication.identity { throw ClaudeQuotaError.loginRequired }
            guard let snapshot = try live ?? (readLegacy ? ClaudeQuotaSnapshot.read(home: config.home) : nil),
                  snapshot.identity == authentication.identity else {
                state.errorMessage = "Claude - Usage not queried"
                return state
            }
            let windows = snapshot.windows.filter {
                $0.value.resetsAt.timeIntervalSince1970.isFinite && $0.value.observedAt <= now.addingTimeInterval(30)
                && $0.value.usedPercentage.isFinite && (0...100).contains($0.value.usedPercentage)
            }
            let active = windows.filter { $0.value.resetsAt > now }
            let undated = live?.undatedWindows ?? [:]
            state.additionalWindows = active.keys.filter { $0.hasPrefix("model:") }.sorted().compactMap { key in
                guard let window = active[key] else { return nil }
                return QuotaWindow(id: key, kind: .model, remaining: 100 - window.usedPercentage,
                                   resetAt: window.resetsAt, minutes: 10080)
            }
            let primary = active["five_hour"]
            let secondary = active["seven_day"]
            state.verifiedLoginID = live?.identity
            // Authentication can finish just after a window expires.
            state.ambiguousPingQuota = live?.ambiguousQuota == true
                || (live?.windows["five_hour"] != nil && primary == nil)
                || (live?.windows["seven_day"] != nil && secondary == nil)
            state.primaryUsedPercent = primary?.usedPercentage ?? undated["five_hour"]?.usedPercentage
            state.primaryResetAt = primary?.resetsAt
            state.primaryWindowMinutes = primary != nil || undated["five_hour"] != nil ? 300 : nil
            state.secondaryUsedPercent = secondary?.usedPercentage ?? undated["seven_day"]?.usedPercentage
            state.secondaryResetAt = secondary?.resetsAt
            state.secondaryWindowMinutes = state.secondaryUsedPercent == nil ? nil : 10080
            state.lastUpdated = (active.values.map(\.observedAt) + undated.values.map(\.observedAt)).min()
            if live?.windows.isEmpty == true && undated.isEmpty {
                state.errorMessage = "Claude · 한도 정보 없음"
            } else if active.isEmpty && undated.isEmpty {
                state.errorMessage = "Claude - Usage not refreshed after reset"
            }
            state.primaryResetObservation = primary == nil ? .checking : .stableObserved
            state.secondaryResetObservation = secondary == nil ? .checking : .stableObserved
        } catch {
            switch error as? ClaudeQuotaError {
            case .loginRequired: state.status = .loginRequired
            case .cliMissing: state.status = .codexNotFound
            case .timeout: state.status = .timeout
            default: state.status = .error
            }
            state.errorMessage = (error as? ClaudeQuotaError)?.errorDescription ?? "Claude - CLI connection check failed"
        }
        return state
    }
}

extension ClaudeQuotaService: LegacySnapshotSource {
    public func hasSnapshot(home: URL) -> Bool { FileManager.default.fileExists(atPath: ClaudeQuotaSnapshot.file(home: home).path) }
    public func readSnapshot(for config: AccountConfig) -> AccountSnapshot { stateSync(for: config) }
}
