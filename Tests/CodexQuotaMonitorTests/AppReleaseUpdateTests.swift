@testable import QuotaCore
@testable import QuotaInfrastructure
// 목적: 공개 릴리스 버전 비교·앱 자산 선택·조회 캐시 검증
// 이용처: 0.1.0의 GitHub Releases 기반 업데이트 확인 회귀 테스트
// 사용방법: swift test --filter AppReleaseUpdateTests
import XCTest
import UserNotifications

/// 사용자 인증이나 실제 API 없이 수행하는 업데이트 확인 검증
@MainActor
final class AppReleaseUpdateTests: XCTestCase {
    /// 문자열 순서와 다른 숫자 버전 및 선행 v 정규화 검증
    func testReleaseVersionsCompareNumerically() throws {
        XCTAssertGreaterThan(try XCTUnwrap(ReleaseVersion("v0.0.10")), try XCTUnwrap(ReleaseVersion("0.0.9")))
        XCTAssertGreaterThan(try XCTUnwrap(ReleaseVersion("0.1.0")), try XCTUnwrap(ReleaseVersion("0.0.99")))
        XCTAssertEqual(ReleaseVersion("v0.1.0"), ReleaseVersion("0.1.0"))
        for invalid in ["", "0.1", "-1.0.0", "0.1.0-beta", "0..1", "0.1.x", "00.1.0"] {
            XCTAssertNil(ReleaseVersion(invalid))
        }
    }

    /// 소스 ZIP을 제외하고 정확한 버전·아키텍처의 앱 ZIP 선택 검증
    func testOnlyMatchingAppArchiveIsSelected() throws {
        let release = try GitHubAppReleaseClient.decode(payload(architecture: "arm64"), architecture: "arm64")
        XCTAssertEqual(release.version, "0.1.0")
        XCTAssertEqual(release.asset?.name, "CodexQuotaChecker-0.1.0-macos-arm64.zip")
        let renamed = assets(name: "LLMQuotaChecker-0.1.0-macos-arm64.zip")
        let preferred = try GitHubAppReleaseClient.decode(payload(["assets": assets() + renamed]), architecture: "arm64")
        XCTAssertEqual(preferred.asset?.name, "LLMQuotaChecker-0.1.0-macos-arm64.zip")
        for repository in ["jh-shi-n/llm_quota_checker", "jh-shi-n/codex_quota_checker", "jh-shi-n/codex_checker"] {
            XCTAssertTrue(GitHubAppReleaseClient.isRepositoryURL(
                URL(string: "https://github.com/\(repository)/releases/tag/0.6.5")!, prefix: "/releases/tag/"))
        }
        for repository in ["someone/llm_quota_checker", "jh-shi-n/llm_quota_checker-other"] {
            XCTAssertFalse(GitHubAppReleaseClient.isRepositoryURL(
                URL(string: "https://github.com/\(repository)/releases/tag/0.6.5")!, prefix: "/releases/tag/"))
        }
        XCTAssertNil(try GitHubAppReleaseClient.decode(payload(architecture: "arm64"), architecture: "x86_64").asset)
        XCTAssertEqual(release.displayVersion, "0.1.0 (빌드 10)")
        XCTAssertEqual(AppVersion.display(version: "0.6.3", build: "28_test"), "0.6.3 (빌드 28_test)")
        XCTAssertEqual(AppVersion.display(version: "0.6.3", build: nil), "0.6.3 (빌드 미제공)")
        for body in ["", "- 앱 버전: `0.0.9`, 빌드: `9`", "- 앱 버전: `0.1.0`, 빌드: `invalid`"] {
            XCTAssertNil(try GitHubAppReleaseClient.decode(payload(["body": body])).build)
        }
        XCTAssertEqual(try GitHubAppReleaseClient.decode(payload(["body": "- 앱 버전: `0.1.0`, 빌드: `10_test`"])).build, "10_test")
    }

    /// 사전·비공개 릴리스와 외부 페이지 URL 차단 검증
    func testInvalidReleaseMetadataIsRejected() throws {
        for changes: [String: Any] in [["draft": true], ["prerelease": true],
                                      ["tag_name": "main"], ["html_url": "https://example.com/release"]] {
            XCTAssertThrowsError(try GitHubAppReleaseClient.decode(payload(changes)))
        }
    }

    /// 성공 결과 재실행 복원·자동 확인 24시간 제한·수동 확인 우회 검증
    func testDailyCachePersistsAndManualCheckBypassesIt() async throws {
        let suite = "CodexQuotaMonitorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let release = try GitHubAppReleaseClient.decode(payload())
        let source = ReleaseSource(release: release)
        let store = AppUpdateStore(currentVersion: "0.0.9", currentBuild: "9_test", defaults: defaults, fetch: { try await source.read() })
        XCTAssertEqual(store.currentVersionDisplay, "0.0.9 (빌드 9_test)")
        await store.check(force: false)?.value
        XCTAssertTrue(store.updateAvailable)
        XCTAssertNil(store.check(force: false))
        await store.check()?.value
        let calls = await source.calls
        XCTAssertEqual(calls, 2)
        let restored = AppUpdateStore(currentVersion: "0.1.0", defaults: defaults, fetch: { try await source.read() })
        XCTAssertNotNil(restored.lastCheckedAt)
        XCTAssertEqual(restored.latest?.displayVersion, "0.1.0 (빌드 10)")
        XCTAssertFalse(restored.updateAvailable)
        XCTAssertNil(restored.check(force: false))
    }

    /// 통신 실패를 최신 버전으로 오인하지 않고 기존 성공 결과 유지 검증
    func testFailedCheckRetainsPriorReleaseAndShowsFailure() async throws {
        let suite = "CodexQuotaMonitorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let release = try GitHubAppReleaseClient.decode(payload())
        let source = ReleaseSource(release: release)
        let store = AppUpdateStore(currentVersion: "0.0.9", defaults: defaults, fetch: { try await source.read() })
        await store.check()?.value
        await source.fail()
        await store.check()?.value
        XCTAssertTrue(store.checkFailed)
        XCTAssertEqual(store.latest, release)
        XCTAssertTrue(store.statusText.contains("실패"))
    }

    func testSystemActionsExcludeQuotaNotificationsAndUnknownVersions() throws {
        let version = "0.9.1"
        let request = AppUpdateNotification.request(for: version)
        let category = AppUpdateNotification.category
        XCTAssertEqual(request.content.categoryIdentifier, category.identifier)
        XCTAssertEqual(category.actions.map(\.title), ["업데이트 설정 열기", "나중에", "이 버전 건너뛰기"])
        for action in AppUpdateNoticeAction.allCases {
            let decoded = AppUpdateNotification.response(identifier: request.identifier,
                category: category.identifier, actionID: action.rawValue)
            XCTAssertEqual(decoded?.0, version)
            XCTAssertEqual(decoded?.1, action)
        }
        XCTAssertEqual(AppUpdateNotification.response(identifier: request.identifier,
            category: category.identifier, actionID: UNNotificationDefaultActionIdentifier)?.1, .open)
        for (id, kind, action) in [(request.identifier, category.identifier, UNNotificationDismissActionIdentifier),
                                   (request.identifier, "quota.reset", UNNotificationDefaultActionIdentifier),
                                   ("reset", category.identifier, "open"),
                                   (request.identifier + ".beta", category.identifier, "open")] {
            XCTAssertNil(AppUpdateNotification.response(identifier: id, category: kind, actionID: action))
        }
    }

    func testDeniedOrFailedSystemDeliveryKeepsMenuAndSuppressesDuplicates() async throws {
        let defaults = try isolatedDefaults()
        let release = try GitHubAppReleaseClient.decode(payload())
        let store = AppUpdateStore(currentVersion: "0.0.9", defaults: defaults, fetch: { release })
        await store.check()?.value
        let version = release.version
        await store.deliverNoticeIfNeeded(authorized: false) { _ in XCTFail("Permission not granted") }
        XCTAssertEqual(store.noticeVersion, version)
        await store.deliverNoticeIfNeeded(authorized: true) { _ in throw URLError(.unknown) }
        XCTAssertTrue(store.needsNotification(version))
        await store.deliverNoticeIfNeeded(authorized: true) { notified in
            XCTAssertEqual(notified, version)
            await store.deliverNoticeIfNeeded(authorized: true) { _ in XCTFail("Delivery still in flight") }
        }
        await store.deliverNoticeIfNeeded(authorized: true) { _ in XCTFail("Duplicate notification") }
        XCTAssertEqual(store.noticeVersion, version)
        XCTAssertFalse(store.needsNotification(version))
        let launched = AppUpdateStore(currentVersion: "0.0.9", defaults: defaults, initiallyOnline: false, fetch: { release })
        XCTAssertTrue(launched.respond(to: version, action: .open))
        XCTAssertFalse(launched.isInstalling)
        XCTAssertFalse(launched.respond(to: version, action: .open))
        launched.setNetworkAvailable(true)
        XCTAssertNil(launched.noticeVersion)
    }

    func testDeliveredNoticeSurvivesTransientFailureAndIsWithdrawnAfterDecisionOrUpgrade() async throws {
        let release = try GitHubAppReleaseClient.decode(payload())
        for upgraded in [false, true] {
            let defaults = try isolatedDefaults()
            let source = ReleaseSource(release: release)
            let store = AppUpdateStore(currentVersion: "0.0.9", defaults: defaults, fetch: { try await source.read() })
            var removed: [String] = []
            store.withdrawNotification = { removed.append($0) }
            await store.check()?.value
            await store.deliverNoticeIfNeeded(authorized: true) { _ in store.setNetworkAvailable(false) }
            XCTAssertNil(store.noticeVersion)
            store.setNetworkAvailable(true)
            XCTAssertFalse(store.needsNotification(release.version))
            await source.fail()
            await store.check()?.value
            XCTAssertTrue(store.checkFailed)
            XCTAssertTrue(removed.isEmpty)
            let restored = AppUpdateStore(currentVersion: upgraded ? release.version : "0.0.9", defaults: defaults,
                                         initiallyOnline: false, fetch: { release })
            restored.withdrawNotification = { removed.append($0) }
            if !upgraded {
                XCTAssertTrue(removed.isEmpty)
                XCTAssertTrue(restored.respond(to: release.version, action: .open))
            }
            XCTAssertEqual(removed, [release.version])
            XCTAssertFalse(restored.isInstalling)
        }
    }

    func testSkipDuringDeliveryCannotRestoreNoticeOrHideNewVersion() async throws {
        let release = try GitHubAppReleaseClient.decode(payload())
        let source = ReleaseSource(release: release)
        let store = AppUpdateStore(currentVersion: "0.0.9", defaults: try isolatedDefaults(), fetch: { try await source.read() })
        await store.check()?.value
        var removed: [String] = []
        store.withdrawNotification = { removed.append($0) }
        await store.deliverNoticeIfNeeded(authorized: true) { notified in
            XCTAssertFalse(store.respond(to: notified, action: .skip))
        }
        XCTAssertEqual(removed, [release.version])
        XCTAssertNil(store.noticeVersion)
        XCTAssertTrue(store.updateAvailable)
        await store.check()?.value
        XCTAssertNil(store.noticeVersion)
        let next = try String(decoding: payload(), as: UTF8.self).replacingOccurrences(of: "0.1.0", with: "0.1.1")
        await source.replace(try GitHubAppReleaseClient.decode(Data(next.utf8)))
        await store.check()?.value
        XCTAssertEqual(store.noticeVersion, "0.1.1")
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "ReleaseChecks." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func assets(name: String = "CodexQuotaChecker-0.1.0-macos-arm64.zip") -> [[String: Any]] {
        let base = "https://github.com/" + GitHubAppReleaseClient.repository + "/releases/download/v0.1.0/" + name
        return [
            ["name": name, "size": 34, "state": "uploaded", "digest": "sha256:" + String(repeating: "a", count: 64),
             "browser_download_url": base],
            ["name": name + ".sig", "size": 64, "state": "uploaded", "browser_download_url": base + ".sig"]
        ]
    }

    func testIncompleteOrMismatchedPairsCannotBeOfferedOrInstalled() async throws {
        let pair = assets()
        let preferred = assets(name: "LLMQuotaChecker-0.1.0-macos-arm64.zip")
        var invalid = [[pair[0]], [pair[1]], [preferred[0], pair[1]]]
        for (index, key, value) in [
            (0, "state", "starter" as Any), (1, "state", "starter"), (0, "digest", NSNull()),
            (0, "digest", "sha256:invalid"), (0, "size", 0), (0, "size", 200_000_001), (1, "size", 63),
            (0, "browser_download_url", "https://example.com/a.zip"),
            (1, "browser_download_url", (pair[1]["browser_download_url"] as! String) + "?redirect=1"),
            (1, "browser_download_url", (pair[1]["browser_download_url"] as! String).replacingOccurrences(of: "v0.1.0", with: "0.0.9"))
        ] {
            var broken = pair
            broken[index][key] = value
            invalid.append(broken)
        }
        for assets in invalid {
            let release = try GitHubAppReleaseClient.decode(payload(["assets": assets]), architecture: "arm64")
            XCTAssertNil(release.asset)
            XCTAssertFalse(GitHubAppReleaseClient.isInstallable(release, architecture: "arm64"))
            do {
                _ = try await AppUpdateInstaller.prepare(release, installedVersion: "0.0.9")
                XCTFail("Incomplete release was accepted")
            } catch AppUpdateInstallError.missingAsset {}
        }
        let fallback = try GitHubAppReleaseClient.decode(payload(["assets": [preferred[0]] + pair]), architecture: "arm64")
        XCTAssertEqual(fallback.asset?.name, pair[0]["name"] as? String)
        for suffix in ["v0.1.0?other=1", "0.0.9", "v0.1.0/", "../v0.1.0", "0.1.0"] {
            let page = "https://github.com/" + GitHubAppReleaseClient.repository + "/releases/tag/" + suffix
            XCTAssertThrowsError(try GitHubAppReleaseClient.decode(payload(["html_url": page])))
        }
    }

    func testIncompleteUploadsRetryThenOfferOnlyNewerCompleteVersion() async throws {
        let clock = TestClock()
        let defaults = try isolatedDefaults()
        let source = ReleaseSource(release: try GitHubAppReleaseClient.decode(payload(["assets": []])))
        let store = AppUpdateStore(currentVersion: "0.0.9", defaults: defaults,
            fetch: { try await source.read() }, now: { clock.date })
        await store.check(force: false)?.value
        XCTAssertTrue(store.hasNewerRelease)
        XCTAssertFalse(store.updateAvailable)
        XCTAssertNil(store.noticeVersion)
        store.install()
        XCTAssertFalse(store.isInstalling)
        clock.advance(899)
        XCTAssertNil(store.check(force: false))
        let release = try GitHubAppReleaseClient.decode(payload())
        await source.replace(release)
        clock.advance(1)
        await store.check(force: false)?.value
        XCTAssertTrue(store.updateAvailable)
        XCTAssertEqual(store.noticeVersion, release.version)
        for installed in ["0.1.0", "0.2.0", "invalid"] {
            let newer = AppUpdateStore(currentVersion: installed, defaults: defaults, now: { clock.date })
            XCTAssertFalse(newer.updateAvailable)
            XCTAssertNil(newer.noticeVersion)
            newer.install()
            XCTAssertFalse(newer.isInstalling)
        }
    }

    func testNoticeActionsPersistPerVersionAndNeverStartInstallation() async throws {
        let clock = TestClock()
        let defaults = try isolatedDefaults()
        let release = try GitHubAppReleaseClient.decode(payload())
        let source = ReleaseSource(release: release)
        func create() -> AppUpdateStore {
            AppUpdateStore(currentVersion: "0.0.9", defaults: defaults, fetch: { try await source.read() }, now: { clock.date })
        }
        let store = create()
        await store.check()?.value
        let version = release.version
        XCTAssertTrue(store.needsNotification(version))
        store.didNotify(version)
        let restored = create()
        XCTAssertFalse(restored.needsNotification(version))
        XCTAssertEqual(restored.noticeVersion, version)
        XCTAssertFalse(restored.respond(to: version, action: .later))
        clock.advance(-60)
        await restored.check()?.value
        XCTAssertNil(restored.noticeVersion)
        clock.advance(60)
        await restored.check()?.value
        clock.advance(86_399)
        let later = create()
        XCTAssertNil(later.noticeVersion)
        XCTAssertTrue(later.updateAvailable)
        clock.advance(1)
        await later.check(force: false)?.value
        XCTAssertTrue(later.needsNotification(version))
        XCTAssertFalse(later.respond(to: version, action: .skip))
        XCTAssertNil(create().noticeVersion)
        await later.check()?.value
        XCTAssertTrue(later.updateAvailable)
        XCTAssertNil(later.noticeVersion)
        let next = try String(decoding: payload(), as: UTF8.self).replacingOccurrences(of: "0.1.0", with: "0.1.1")
        await source.replace(try GitHubAppReleaseClient.decode(Data(next.utf8)))
        await later.check()?.value
        XCTAssertEqual(later.noticeVersion, "0.1.1")
        XCTAssertFalse(later.respond(to: version, action: .open))
        XCTAssertTrue(later.respond(to: "0.1.1", action: .open))
        XCTAssertFalse(later.respond(to: "0.1.1", action: .open))
        XCTAssertFalse(later.isInstalling)
        XCTAssertNil(create().noticeVersion)
    }

    func testDailyChecksCoalesceAndResumeAfterNetworkLossAndCancellation() async throws {
        let clock = TestClock()
        let source = ReleaseSource(release: try GitHubAppReleaseClient.decode(payload()))
        let store = AppUpdateStore(currentVersion: "0.0.9", defaults: try isolatedDefaults(), initiallyOnline: false,
            fetch: { try await source.read() }, now: { clock.date })
        store.startAutomaticChecks()
        defer { store.cancel() }
        XCTAssertNil(store.check())
        store.setNetworkAvailable(true)
        let first = try XCTUnwrap(store.check())
        XCTAssertEqual(store.check(force: false), first)
        await first.value
        let count = await source.calls
        XCTAssertEqual(count, 1)
        clock.advance(86_400)
        XCTAssertFalse(store.updateAvailable)
        await source.fail()
        await store.check(force: false)?.value
        XCTAssertTrue(store.checkFailed)
        XCTAssertNil(store.noticeVersion)
        XCTAssertNil(store.check(force: false))
        store.setNetworkAvailable(false)
        await source.replace(try GitHubAppReleaseClient.decode(payload()))
        store.setNetworkAvailable(true)
        await store.check(force: false)?.value
        XCTAssertTrue(store.updateAvailable)
        XCTAssertFalse(store.checkFailed)
        let interrupted = try XCTUnwrap(store.check())
        store.setNetworkAvailable(false)
        await interrupted.value
        XCTAssertFalse(store.isChecking)
        XCTAssertNil(store.noticeVersion)
        XCTAssertFalse(store.updateAvailable)
        store.setNetworkAvailable(true)
        XCTAssertNotNil(store.noticeVersion)
        let canceled = try XCTUnwrap(store.check())
        canceled.cancel()
        await canceled.value
        XCTAssertFalse(store.isChecking)
        XCTAssertNotNil(store.check())
    }

    func testNextCheckUsesCompletionTimeAndEarlierSnoozedReminder() async throws {
        let clock = TestClock()
        let source = ReleaseSource(release: try GitHubAppReleaseClient.decode(payload()))
        let store = AppUpdateStore(currentVersion: "0.0.9", defaults: try isolatedDefaults(),
                                   fetch: { try await source.read() }, now: { clock.date })
        store.startAutomaticChecks()
        defer { store.cancel() }
        XCTAssertNil(store.nextCheckDelay)
        await store.check(force: false)?.value
        XCTAssertEqual(store.nextCheckDelay, 86_400)
        clock.advance(90)
        XCTAssertFalse(store.respond(to: "0.1.0", action: .later))
        clock.advance(86_310)
        await store.check(force: false)?.value
        XCTAssertEqual(store.nextCheckDelay, 90)
        XCTAssertNil(store.noticeVersion)
        clock.advance(90)
        XCTAssertNil(store.check(force: false))
        XCTAssertEqual(store.noticeVersion, "0.1.0")
        XCTAssertEqual(store.nextCheckDelay, 86_310)
        await source.fail()
        await store.check()?.value
        XCTAssertEqual(store.nextCheckDelay, 900)
        store.setNetworkAvailable(false)
        XCTAssertNil(store.nextCheckDelay)
    }

    func testExpiredInstallActionRefreshesMetadataWithoutStartingAnInstall() async throws {
        for drift in [86_400.0, -60] {
            let clock = TestClock()
            let source = ReleaseSource(release: try GitHubAppReleaseClient.decode(payload()))
            let store = AppUpdateStore(currentVersion: "0.0.9", defaults: try isolatedDefaults(),
                fetch: { try await source.read() }, now: { clock.date })
            await store.check()?.value
            XCTAssertTrue(store.updateAvailable)
            clock.advance(drift)
            XCTAssertFalse(store.updateAvailable)
            store.install()
            XCTAssertTrue(store.isChecking)
            XCTAssertFalse(store.isInstalling)
            await store.check(force: false)?.value
            let calls = await source.calls
            XCTAssertEqual(calls, 2)
            XCTAssertTrue(store.updateAvailable)
            XCTAssertFalse(store.isInstalling)
        }
    }

    func testLegacyAndStaleCachesRequireFreshMetadata() async throws {
        let clock = TestClock()
        let defaults = try isolatedDefaults()
        let release = try GitHubAppReleaseClient.decode(payload())
        let source = ReleaseSource(release: release)
        let zip = try XCTUnwrap(release.asset)
        let legacy = AppRelease(version: release.version, pageURL: release.pageURL,
            asset: AppReleaseAsset(name: zip.name, url: zip.url, size: zip.size, digest: zip.digest))
        XCTAssertFalse(GitHubAppReleaseClient.isInstallable(legacy))
        let key = "CodexQuotaMonitor.appUpdateCache"
        struct OldCache: Codable { let release: AppRelease; let checkedAt: Date }
        let data = try JSONEncoder().encode(OldCache(release: legacy, checkedAt: clock.date))
        defaults.set(data, forKey: key)
        let store = AppUpdateStore(currentVersion: "0.0.9", defaults: defaults,
            fetch: { try await source.read() }, now: { clock.date })
        XCTAssertEqual(store.latest, legacy)
        XCTAssertNil(store.noticeVersion)
        XCTAssertFalse(store.updateAvailable)
        await store.check(force: false)?.value
        XCTAssertTrue(store.updateAvailable)
        await source.fail()
        await store.check()?.value
        XCTAssertEqual(store.latest, release)
        XCTAssertNil(store.noticeVersion)
        XCTAssertFalse(store.updateAvailable)
        let restored = AppUpdateStore(currentVersion: "0.0.9", defaults: defaults, now: { clock.date })
        XCTAssertTrue(restored.checkFailed)
        XCTAssertEqual(restored.latest, release)
        XCTAssertFalse(restored.updateAvailable)
        XCTAssertNil(restored.noticeVersion)
        clock.advance(900)
        await store.check(force: false)?.value
        let attempts = await source.calls
        XCTAssertEqual(attempts, 3)
    }

    /// GitHub 응답과 같은 공개 메타데이터 fixture 생성
    private func payload(_ changes: [String: Any] = [:], architecture: String = GitHubAppReleaseClient.architecture) throws -> Data {
        let root = "https://github.com/jh-shi-n/llm_quota_checker"
        var object: [String: Any] = ["tag_name": "v0.1.0", "draft": false, "prerelease": false,
            "body": "## LLM Quota Checker 0.1.0\n\n- 앱 버전: `0.1.0`, 빌드: `10`\n- 지원 환경: Apple Silicon, macOS 14 이상",
            "html_url": root + "/releases/tag/v0.1.0", "assets":
                assets(name: "CodexQuotaChecker-0.1.0-source.zip") + assets(name: "CodexQuotaChecker-0.1.0-macos-\(architecture).zip")]
        object.merge(changes) { _, new in new }
        return try JSONSerialization.data(withJSONObject: object)
    }
}

/// 공개 API 대신 성공·실패 응답과 호출 횟수 제공
private actor ReleaseSource {
    private var release: AppRelease
    private(set) var calls = 0
    private var shouldFail = false

    /// 정상 공개 릴리스 fixture 지정
    init(release: AppRelease) { self.release = release }

    /// 이후 확인을 통신 실패로 전환
    func fail() { shouldFail = true }
    func replace(_ value: AppRelease) {
        release = value
        shouldFail = false
    }

    /// 호출 횟수 기록 후 지정 응답 반환
    func read() throws -> AppRelease {
        calls += 1
        if shouldFail { throw URLError(.notConnectedToInternet) }
        return release
    }
}

@MainActor
private final class TestClock {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ interval: TimeInterval) { date.addTimeInterval(interval) }
}
