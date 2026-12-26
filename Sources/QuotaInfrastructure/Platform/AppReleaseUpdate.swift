import QuotaCore
// 목적: 공개 GitHub 릴리스와 설치 버전 비교
// 이용처: 앱 업데이트 확인·배포 파일 선택
// 사용방법: GitHubAppReleaseClient.fetch 후 ReleaseVersion 숫자 비교
import Foundation

/// 안정 릴리스의 숫자 버전 비교와 선행 v 정규화
public struct ReleaseVersion: Comparable, Equatable, Sendable {
    public let text: String
    private let parts: [Int]

    /// 누락·음수·사전 릴리스·비정상 숫자 제외
    public init?(_ value: String) {
        let normalized = value.hasPrefix("v") ? String(value.dropFirst()) : value
        let components = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3, components.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) else { return nil }
        let numbers = components.compactMap { Int($0) }
        guard numbers.count == 3, numbers.map(String.init).joined(separator: ".") == normalized else { return nil }
        text = normalized
        parts = numbers
    }

    /// 문자열 순서와 독립적인 major·minor·patch 비교
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }

    /// 태그 표기 차이를 제외한 숫자 버전 동등성 비교
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.parts == rhs.parts }
}

/// 소스 ZIP과 구분되는 macOS 앱 배포 파일
public struct AppReleaseAsset: Codable, Equatable, Sendable {
    public let name: String
    public let url: URL
    public let size: Int64
    public let digest: String?
    // Missing in the cache from older builds. Require a fresh check before offering an installation.
    public let signatureURL: URL?

    init(name: String, url: URL, size: Int64, digest: String?, signatureURL: URL? = nil) {
        self.name = name
        self.url = url
        self.size = size
        self.digest = digest
        self.signatureURL = signatureURL
    }
}

/// 공개 릴리스의 버전·안내 페이지·플랫폼별 앱 자산
public struct AppRelease: Codable, Equatable, Sendable {
    public let version: String
    public let pageURL: URL
    public let asset: AppReleaseAsset?
    public let build: String?
    public var displayVersion: String { AppVersion.display(version: version, build: build) }

    /// 이전 캐시·호출부의 빌드 미제공 호환성 유지
    public init(version: String, pageURL: URL, asset: AppReleaseAsset?, build: String? = nil) {
        self.version = version
        self.pageURL = pageURL
        self.asset = asset
        self.build = build
    }
}

/// 인증·할당량·모델 실행과 무관한 공개 릴리스 전용 조회
public enum GitHubAppReleaseClient {
    public static let repository = "jh-shi-n/llm_quota_checker"
    public static let endpoint = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    public static var architecture: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    /// 시간 제한 10초의 최신 공개 안정 릴리스 조회
    public static func fetch() async throws -> AppRelease {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("LLMQuotaChecker/\(AppVersion.current)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200, data.count <= 2_000_000 else {
            throw URLError(.badServerResponse)
        }
        return try decode(data)
    }

    /// 안정 태그 검증 및 실행 아키텍처에 맞는 앱 ZIP 선택
    public static func decode(_ data: Data, architecture: String = GitHubAppReleaseClient.architecture) throws -> AppRelease {
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard !payload.draft, !payload.prerelease, let version = ReleaseVersion(payload.tag_name),
              let page = URL(string: payload.html_url), isReleasePage(page, version: version.text),
              page.lastPathComponent == payload.tag_name else { throw URLError(.cannotParseResponse) }
        let build = releaseBuild(body: payload.body, version: version)
        for name in archiveNames(version.text, architecture: architecture) {
            guard let zip = payload.assets.first(where: { $0.name == name && $0.state == "uploaded" }),
                  let signature = payload.assets.first(where: { $0.name == name + ".sig" && $0.state == "uploaded" }),
                  signature.size == 64, let url = URL(string: zip.browser_download_url),
                  let signatureURL = URL(string: signature.browser_download_url) else { continue }
            let asset = AppReleaseAsset(name: name, url: url, size: zip.size, digest: zip.digest, signatureURL: signatureURL)
            let release = AppRelease(version: version.text, pageURL: page, asset: asset, build: build)
            if isInstallable(release, architecture: architecture) { return release }
        }
        return AppRelease(version: version.text, pageURL: page, asset: nil, build: build)
    }

    private static func archiveNames(_ version: String, architecture: String) -> [String] {
        ["LLMQuotaChecker", "CodexQuotaChecker"].map { "\($0)-\(version)-macos-\(architecture).zip" }
    }

    static func isReleasePage(_ url: URL, version: String) -> Bool {
        guard let parsed = ReleaseVersion(version), parsed.text == version else { return false }
        return repositories.contains {
            let root = "https://github.com/\($0)/releases/tag/"
            return url.absoluteString == root + version || url.absoluteString == root + "v" + version
        }
    }

    /// Use one eligibility rule for fresh results, old caches and the install entry point.
    static func isInstallable(_ release: AppRelease, architecture: String = GitHubAppReleaseClient.architecture) -> Bool {
        let page = release.pageURL
        guard isReleasePage(page, version: release.version), let asset = release.asset,
              archiveNames(release.version, architecture: architecture).contains(asset.name),
              asset.size > 0, asset.size <= Int64(BoundedZipExtractor.maximumArchiveBytes),
              AppUpdateInstaller.validDigest(asset.digest) else { return false }
        let expected = page.absoluteString.replacingOccurrences(of: "/releases/tag/", with: "/releases/download/") + "/" + asset.name
        return asset.url.absoluteString == expected && asset.signatureURL?.absoluteString == expected + ".sig"
    }

    /// 릴리스 템플릿의 동일 버전 행에서만 빌드 번호 추출
    private static func releaseBuild(body: String?, version: ReleaseVersion) -> String? {
        guard let body,
              let pattern = try? NSRegularExpression(pattern: #"(?m)^[-*][ \t]*앱 버전:[ \t]*`?([^`,\s]+)`?[ \t]*,[ \t]*빌드:[ \t]*`?([0-9]+(?:_test)?)`?[ \t]*\r?$"#),
              let match = pattern.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
              let versionRange = Range(match.range(at: 1), in: body),
              ReleaseVersion(String(body[versionRange])) == version,
              let buildRange = Range(match.range(at: 2), in: body) else { return nil }
        return String(body[buildRange])
    }

    private static let repositories = [repository, "jh-shi-n/codex_quota_checker", "jh-shi-n/codex_checker"]

    /// 배포 안내·다운로드 경로의 저장소 범위 제한
    public static func isRepositoryURL(_ url: URL, prefix: String) -> Bool {
        repositories.contains { url.absoluteString.hasPrefix("https://github.com/\($0)\(prefix)") }
            && url.query == nil && url.fragment == nil && url.standardized == url
    }

    /// GitHub 공개 릴리스 응답의 필요한 필드만 복원
    private struct Payload: Decodable {
        let tag_name: String
        let html_url: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
        let body: String?
    }

    /// API의 배포 자산 이름·URL·무결성 정보
    private struct Asset: Decodable {
        let name: String
        let browser_download_url: String
        let state: String?
        let size: Int64
        let digest: String?
    }
}
