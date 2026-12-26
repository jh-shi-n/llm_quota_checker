import QuotaCore
// 목적: 최신 릴리스 확인 상태·일일 캐시·중복 요청 관리
// 이용처: 설정의 앱 업데이트 확인과 앱 시작 자동 확인
// 사용방법: 시작 시 check(force: false), 수동 확인 시 check 호출
import Combine
import Foundation
import AppKit

public typealias AppReleaseFetch = @Sendable () async throws -> AppRelease

/// 계정 조회와 분리한 앱 업데이트 확인 상태
@MainActor
public final class AppUpdateStore: ObservableObject {
    @Published public private(set) var latest: AppRelease?
    @Published public private(set) var lastCheckedAt: Date?
    @Published public private(set) var isChecking = false
    @Published public private(set) var checkFailed = false
    @Published public private(set) var isInstalling = false
    @Published public private(set) var installationError: String?
    public let currentVersion: String
    public let currentBuild: String?
    public var currentVersionDisplay: String { AppVersion.display(version: currentVersion, build: currentBuild) }
    @Published public private(set) var noticeVersion: String?
    @Published public private(set) var isOnline: Bool
    private let defaults: UserDefaults
    private let notices: UpdateNoticeHistory
    private var failedAt: Date?
    private var automaticChecksEnabled = false
    package var withdrawNotification: ((String) -> Void)? {
        didSet { reconcileDeliveredNotice() }
    }
    private var sendingNotifications = Set<String>()
    private var automaticTask: Task<Void, Never>?
    private let fetch: AppReleaseFetch
    private let now: () -> Date
    private var task: Task<Void, Never>?
    private var operationID: UUID?
    private var installationTask: Task<Void, Never>?
    private var installationID: UUID?
    private var failureObservation: Task<Void, Never>?
    private var pendingFailureAlert: String?
    private let presentFailure: @MainActor (String, AppOperationFailure?) -> Void
    private var failureContext: AppOperationFailure?
    private static let cacheKey = "CodexQuotaMonitor.appUpdateCache"

    /// 설치 버전과 저장된 공개 릴리스 캐시 복원
    public init(currentVersion: String = AppVersion.current, currentBuild: String? = AppVersion.build,
                defaults: UserDefaults = .standard, initiallyOnline: Bool = true,
                fetch: @escaping AppReleaseFetch = GitHubAppReleaseClient.fetch,
                now: @escaping () -> Date = { Date() },
                presentFailure: @escaping @MainActor (String, AppOperationFailure?) -> Void = {
                    AppErrorPresenter.present(title: "업데이트 실패했습니다", message: $0, failure: $1)
                }) {
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        self.defaults = defaults
        self.notices = UpdateNoticeHistory(defaults: defaults)
        self.isOnline = initiallyOnline
        self.fetch = fetch
        self.now = now
        self.presentFailure = presentFailure
        if defaults === UserDefaults.standard, let notice = AppUpdateState.takeFailure() {
            notice.failure.record()
            installationError = notice.message
            failureContext = notice.failure
            if notice.shouldAlert { pendingFailureAlert = notice.message }
        }
        if let data = defaults.data(forKey: Self.cacheKey),
           let cache = try? JSONDecoder().decode(Cache.self, from: data),
           GitHubAppReleaseClient.isReleasePage(cache.release.pageURL, version: cache.release.version) {
            latest = cache.release
            if cache.pairedAssetsChecked == true {
                lastCheckedAt = cache.checkedAt
                failedAt = cache.failedAt
                checkFailed = cache.failedAt != nil
            }
        }
        refreshNotice()
    }

    public var hasNewerRelease: Bool {
        guard let latest, let installed = ReleaseVersion(currentVersion), let released = ReleaseVersion(latest.version) else { return false }
        return released > installed
    }

    private var needsFiles: Bool {
        guard hasNewerRelease, let latest else { return false }
        return !GitHubAppReleaseClient.isInstallable(latest)
    }

    private func recent(_ date: Date?, interval: TimeInterval) -> Bool {
        guard let date else { return false }
        let elapsed = now().timeIntervalSince(date)
        return elapsed >= 0 && elapsed < interval
    }

    public var updateAvailable: Bool {
        isOnline && !checkFailed && hasNewerRelease && !needsFiles && recent(lastCheckedAt, interval: 86_400)
    }

    public var statusText: String {
        if isInstalling { return "다운로드·검증 후 앱을 재실행합니다." }
        if !isOnline { return "네트워크에 연결되면 업데이트를 확인합니다." }
        if isChecking { return "새 버전을 확인하고 있습니다." }
        if checkFailed { return AppErrorCode.updateCheck.message("업데이트 확인에 실패했습니다. 다시 시도해 주세요.") }
        guard latest != nil else { return "아직 새 버전을 확인하지 않았습니다." }
        guard recent(lastCheckedAt, interval: 86_400) else { return "새 버전을 다시 확인해 주세요." }
        if needsFiles { return "이 Mac에 맞는 배포 파일과 서명을 아직 확인하지 못했습니다." }
        return updateAvailable ? "새 버전을 사용할 수 있습니다." : "사용 가능한 새 버전이 없습니다."
    }

    /// A temporary loss of connectivity or freshness must not erase a delivered notification.
    private func reconcileDeliveredNotice() {
        guard let withdrawNotification, let sent = notices.lastDelivered else { return }
        guard !isInstalling, latest?.version == sent, hasNewerRelease, !needsFiles, notices.delivered(sent) else {
            notices.lastDelivered = nil
            withdrawNotification(sent)
            return
        }
    }

    private func refreshNotice() {
        reconcileDeliveredNotice()
        let next = updateAvailable && !isInstalling ? latest?.version : nil
        let visible = next.flatMap { notices.shouldShow($0, at: now()) ? $0 : nil }
        if visible != noticeVersion { noticeVersion = visible }
    }

    package func needsNotification(_ version: String) -> Bool {
        noticeVersion == version && updateAvailable && notices.needsDelivery(version, at: now())
    }

    package func didNotify(_ version: String) {
        guard !isInstalling, latest?.version == version, hasNewerRelease, !needsFiles,
              notices.needsDelivery(version, at: now()) else {
            withdrawNotification?(version)
            return
        }
        notices.save(version, action: nil, at: now())
    }

    package func deliverNoticeIfNeeded(authorized: Bool, send: @MainActor (String) async throws -> Void) async {
        guard authorized, let version = noticeVersion, needsNotification(version),
              sendingNotifications.insert(version).inserted else { return }
        defer { sendingNotifications.remove(version) }
        do {
            try await send(version)
            didNotify(version)
        } catch {
            // Keep the menu item available when Notification Center rejects a request.
        }
    }

    /// Only the settings screen initiates installation. Reject stale notification/menu actions.
    @discardableResult
    package func respond(to version: String, action: AppUpdateNoticeAction) -> Bool {
        // A Notification Center action can launch the app before the first network path arrives.
        guard !isInstalling, latest?.version == version, hasNewerRelease, !needsFiles,
              (noticeVersion == version && updateAvailable) || notices.delivered(version) else {
            refreshNotice()
            check(force: false)
            return false
        }
        notices.save(version, action: action, at: now())
        refreshNotice()
        scheduleNextCheck()
        return action == .open
    }

    package func startAutomaticChecks() {
        guard !automaticChecksEnabled else { return }
        automaticChecksEnabled = true
        check(force: false)
    }

    /// Wake at the first due check or deferred reminder without polling while offline.
    var nextCheckDelay: TimeInterval? {
        guard isOnline, !isChecking, !isInstalling else { return nil }
        let interval: TimeInterval = checkFailed || needsFiles ? 900 : 86_400
        guard let date = checkFailed ? failedAt : lastCheckedAt else { return 0 }
        let time = now()
        let age = time.timeIntervalSince(date)
        guard age >= 0, age < interval else { return 0 }
        let delay = interval - age
        if updateAvailable, let version = latest?.version, let reminder = notices.reminderDelay(version, at: time) {
            return min(delay, reminder)
        }
        return delay
    }

    private func scheduleNextCheck() {
        automaticTask?.cancel()
        automaticTask = nil
        guard automaticChecksEnabled, let delay = nextCheckDelay else { return }
        automaticTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(1, delay))) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.automaticTask = nil
            self.check(force: false)
        }
    }

    package func setNetworkAvailable(_ available: Bool) {
        guard isOnline != available else { return }
        isOnline = available
        if available {
            failedAt = nil
            check(force: checkFailed || needsFiles)
        } else {
            cancelCheck()
            refreshNotice()
            scheduleNextCheck()
        }
    }

    /// Healthy checks last one day. Retry incomplete uploads and transient failures within 15 minutes.
    @discardableResult
    public func check(force: Bool = true) -> Task<Void, Never>? {
        guard isOnline, !isInstalling else { return nil }
        if let task { return task }
        if !force, let delay = nextCheckDelay, delay > 0 {
            refreshNotice()
            scheduleNextCheck()
            return nil
        }
        let id = UUID()
        operationID = id
        isChecking = true
        scheduleNextCheck()
        refreshNotice()
        let task = Task { [weak self, fetch] in
            defer {
                if let self, self.operationID == id {
                    self.isChecking = false
                    self.task = nil
                    self.operationID = nil
                    self.refreshNotice()
                    self.scheduleNextCheck()
                }
            }
            guard !Task.isCancelled else { return }
            do {
                let release = try await fetch()
                guard !Task.isCancelled, let self, self.operationID == id else { return }
                guard GitHubAppReleaseClient.isReleasePage(release.pageURL, version: release.version) else {
                    throw URLError(.cannotParseResponse)
                }
                let checkedAt = self.now()
                self.latest = release
                self.lastCheckedAt = checkedAt
                self.checkFailed = false
                self.failedAt = nil
                self.persistCache()
            } catch {
                guard !Task.isCancelled, let self, self.operationID == id else { return }
                self.checkFailed = true
                self.failedAt = self.now()
                self.persistCache()
            }
        }
        self.task = task
        return task
    }

    private func persistCache() {
        guard let latest, let lastCheckedAt else { return }
        let cache = Cache(release: latest, checkedAt: lastCheckedAt, pairedAssetsChecked: true, failedAt: failedAt)
        if let data = try? JSONEncoder().encode(cache) { defaults.set(data, forKey: Self.cacheKey) }
    }

    private func cancelCheck() {
        operationID = nil
        task?.cancel()
        task = nil
        isChecking = false
    }

    /// 종료 시 공개 API 요청 취소 및 뒤늦은 응답 반영 방지
    public func cancel() {
        failureObservation?.cancel()
        failureObservation = nil
        automaticChecksEnabled = false
        automaticTask?.cancel()
        automaticTask = nil
        cancelCheck()
        installationID = nil
        installationTask?.cancel()
        installationTask = nil
        isInstalling = false
    }

    /// 사용자 선택 시 검증된 배포 파일 준비·교체 도구 실행 후 현재 앱 종료
    public func install() {
        guard isOnline, !isInstalling, !isChecking else { return }
        guard updateAvailable, let latest else {
            // A visible install action can outlive its metadata after sleep or a clock change.
            // Refresh only. Installation still requires another deliberate click.
            if hasNewerRelease && !recent(lastCheckedAt, interval: 86_400) { check() }
            return
        }
        let id = UUID()
        installationID = id
        isInstalling = true
        scheduleNextCheck()
        refreshNotice()
        installationError = nil
        installationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let prepared = try await AppUpdateInstaller.prepare(latest, installedVersion: self.currentVersion)
                guard !Task.isCancelled, self.installationID == id else {
                    try? FileManager.default.removeItem(at: prepared.directory)
                    return
                }
                do { try await AppUpdateInstaller.launch(prepared) }
                catch {
                    try? FileManager.default.removeItem(at: prepared.directory)
                    throw error
                }
                guard !Task.isCancelled, self.installationID == id else { return }
                AppTerminationRequest.schedule { [weak self] in self?.installationID == id }
            } catch {
                guard !Task.isCancelled, self.installationID == id else { return }
                let failure = AppOperationFailure.update(error)
                failure.record()
                let message = "업데이트 실패했습니다.\n" + failure.userMessage
                self.installationError = message
                self.failureContext = failure
                self.isInstalling = false
                self.installationTask = nil
                self.refreshNotice()
                self.scheduleNextCheck()
                self.presentFailure(message, failure)
            }
        }
    }

    /// 이전 helper 결과 알림과 복원 앱 시작 이후 확정되는 최종 결과 관찰
    public func observeInstallationFailure() {
        AppUpdateState.registerFailureObserver()
        if let message = pendingFailureAlert {
            pendingFailureAlert = nil
            presentFailure(message, failureContext)
        }
        guard failureObservation == nil else { return }
        failureObservation = Task { [weak self] in
            for _ in 0..<240 {
                guard !Task.isCancelled else { return }
                if let notice = AppUpdateState.takeFailure() {
                    notice.failure.record()
                    self?.installationError = notice.message
                    self?.failureContext = notice.failure
                    if notice.shouldAlert { self?.presentFailure(notice.message, notice.failure) }
                }
                let pending = AppUpdateState.directory.appendingPathComponent("pending.json")
                let result = AppUpdateState.directory.appendingPathComponent("result.json")
                if !FileManager.default.fileExists(atPath: pending.path),
                   !FileManager.default.fileExists(atPath: result.path) { break }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            self?.failureObservation = nil
        }
    }

    /// 인증·계정 정보 없는 마지막 성공 결과 저장
    private struct Cache: Codable {
        let release: AppRelease
        let checkedAt: Date
        let pairedAssetsChecked: Bool?
        let failedAt: Date?
    }
}
