import QuotaCore
// 목적: OpenAI 공개 서비스 상태의 조회 및 계정 간 공유
// 이용처: 할당량 조회에 동반되는 공용 상태 갱신과 장애 표시
// 사용방법: 앱에서 저장소 하나 생성 후 일반 할당량 조회마다 refresh 호출
import Combine
import Foundation

/// 공개 상태 응답의 서비스별 식별자·이름·운영 상태
public struct OpenAIServiceComponent: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let status: String

    /// 예시·테스트 및 외부 제공자의 상태 항목 구성
    public init(id: String, name: String, status: String) {
        self.id = id
        self.name = name
        self.status = status
    }

    public var isAffected: Bool { status != "operational" }

    /// 알려진 운영 상태의 한글 표시 및 새 상태의 원문 보존
    public var statusText: String {
        switch status {
        case "operational": return "정상"
        case "degraded_performance": return "성능 저하"
        case "partial_outage": return "부분 장애"
        case "major_outage": return "서비스 장애"
        case "under_maintenance": return "점검 중"
        case "incident_reported": return "이슈 보고됨"
        default: return "상태 확인 필요 (\(status))"
        }
    }
}

/// 마지막 성공 조회 시각과 계정에 독립적인 공용 서비스 상태
public struct OpenAIServiceStatusSnapshot: Equatable, Sendable {
    public let checkedAt: Date
    public let components: [OpenAIServiceComponent]
    public let unattributedIssue: OpenAIServiceComponent?
    public var affectedComponents: [OpenAIServiceComponent] {
        unattributedIssue == nil ? components.filter(\.isAffected) : []
    }
    public var hasIssues: Bool { unattributedIssue != nil || !affectedComponents.isEmpty }

    /// 성공적으로 수신한 서비스 목록과 클라이언트 확인 시각 결합
    public init(checkedAt: Date, components: [OpenAIServiceComponent]) {
        self.checkedAt = checkedAt
        self.components = components
        self.unattributedIssue = nil
    }

    /// 전체 정상은 개별 기능에 반영하고 영향 범위가 없는 장애는 개별 상태와 분리
    public init(checkedAt: Date, serviceNames: [String], overallStatus: String) {
        self.checkedAt = checkedAt
        let healthy = overallStatus == "operational"
        self.unattributedIssue = healthy ? nil : .init(id: "overall", name: "서비스 전체", status: overallStatus)
        self.components = serviceNames.map {
            .init(id: $0, name: $0, status: healthy ? "operational" : "impact_unconfirmed")
        }
    }
}

public typealias OpenAIServiceStatusFetch = @Sendable () async throws -> [OpenAIServiceComponent]

/// 인증·계정 경로·모델 요청 없이 공개 상태 JSON만 조회하는 클라이언트
public enum OpenAIServiceStatusClient {
    public static let endpoint = URL(string: "https://status.openai.com/api/v2/components.json")!

    /// 캐시 재사용 없는 제한 시간 10초의 공개 서비스 목록 조회
    public static func fetch() async throws -> [OpenAIServiceComponent] {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              data.count <= 2_000_000 else { throw URLError(.badServerResponse) }
        return try decode(data)
    }

    /// 비정상·빈 응답을 전체 정상 상태로 오인하지 않는 목록 검증
    static func decode(_ data: Data) throws -> [OpenAIServiceComponent] {
        let components = try JSONDecoder().decode(Payload.self, from: data).components
        guard !components.isEmpty,
              components.allSatisfy({ !$0.id.isEmpty && !$0.name.isEmpty && !$0.status.isEmpty }),
              Set(components.map(\.id)).count == components.count else { throw URLError(.cannotParseResponse) }
        return components
    }

    /// 공개 응답에서 필요한 서비스 목록만 복원하는 직렬화 경계
    private struct Payload: Decodable {
        let components: [OpenAIServiceComponent]
    }
}

/// 네 계정의 화면에 동일 결과를 전달하고 중복 조회를 합치는 저장소
@MainActor
public final class OpenAIServiceStatusStore: ObservableObject {
    public var canRefresh: @MainActor () -> Bool = { true }
    @Published public private(set) var snapshot: OpenAIServiceStatusSnapshot?
    @Published public private(set) var isLoading = false
    @Published public private(set) var refreshFailed = false

    private let fetchSnapshot: @Sendable () async throws -> OpenAIServiceStatusSnapshot
    private let now: @Sendable () -> Date
    private let minimumRefreshInterval: TimeInterval
    private var requestID: UUID?
    private var inFlight: Task<Void, Never>?

    /// 공개 클라이언트 또는 격리된 테스트 제공자·시계 연결
    public convenience init(
        snapshot: OpenAIServiceStatusSnapshot? = nil,
        fetch: @escaping OpenAIServiceStatusFetch = OpenAIServiceStatusClient.fetch,
        minimumRefreshInterval: TimeInterval = 0,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(snapshot: snapshot, fetchSnapshot: {
            let components = try await fetch()
            return .init(checkedAt: now(), components: components)
        }, minimumRefreshInterval: minimumRefreshInterval, now: now)
    }

    public init(
        snapshot: OpenAIServiceStatusSnapshot? = nil,
        fetchSnapshot: @escaping @Sendable () async throws -> OpenAIServiceStatusSnapshot,
        minimumRefreshInterval: TimeInterval = 0,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.snapshot = snapshot
        self.fetchSnapshot = fetchSnapshot
        self.minimumRefreshInterval = minimumRefreshInterval
        self.now = now
    }

    /// 할당량 조회에 동반되는 공용 갱신; 진행 중 요청 공유 및 실패 시 이전 성공 결과 보존
    @discardableResult
    public func refresh() -> Task<Void, Never> {
        guard canRefresh() else { return Task {} }
        if let inFlight, !inFlight.isCancelled { return inFlight }
        if minimumRefreshInterval > 0, !refreshFailed, let checkedAt = snapshot?.checkedAt,
           (0..<minimumRefreshInterval).contains(now().timeIntervalSince(checkedAt)) { return Task {} }
        let id = UUID()
        requestID = id
        isLoading = true
        let task = Task { [weak self, fetchSnapshot] in
            defer {
                if self?.requestID == id {
                    self?.isLoading = false
                    self?.requestID = nil
                    self?.inFlight = nil
                }
            }
            guard !Task.isCancelled, self?.canRefresh() == true else { return }
            do {
                let snapshot = try await fetchSnapshot()
                guard !snapshot.components.isEmpty else { throw URLError(.cannotParseResponse) }
                guard !Task.isCancelled, self?.canRefresh() == true, self?.requestID == id else { return }
                self?.snapshot = snapshot
                self?.refreshFailed = false
            } catch {
                guard !Task.isCancelled, self?.canRefresh() == true, self?.requestID == id else { return }
                self?.refreshFailed = true
            }
        }
        inFlight = task
        return task
    }

    /// 앱 종료 시 공용 요청 취소 및 늦은 결과 반영 방지
    public func cancel() {
        inFlight?.cancel()
        inFlight = nil
        requestID = nil
        isLoading = false
    }
}


/// 계정·인증정보 전송 없이 공식 상태 목록만 조회하는 클라이언트
public enum ClaudeServiceStatusClient {
    public static let endpoint = URL(string: "https://status.claude.com/api/v2/components.json")!

    /// 제한시간 10초·응답 크기 2MB의 공개 상태 조회
    public static func fetch() async throws -> [OpenAIServiceComponent] {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              data.count <= 2_000_000 else { throw URLError(.badServerResponse) }
        return try decode(data)
    }

    /// 공용 상태 항목 검증을 재사용하며 API·Code 항목의 실제 존재 확인
    static func decode(_ data: Data) throws -> [OpenAIServiceComponent] {
        let components = try OpenAIServiceStatusClient.decode(data)
        guard components.contains(where: { $0.name.contains("api.anthropic.com") || $0.name == "Claude API" }),
              components.contains(where: { $0.name == "Claude Code" }) else { throw URLError(.cannotParseResponse) }
        return components
    }
}
