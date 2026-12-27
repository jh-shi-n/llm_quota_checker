@testable import QuotaCore
@testable import QuotaFeatures
// 목적: 자동 Ping 초기화 감지·잔량 경계·재시도·취소·중복 방지 검증
// 이용처: 실제 CLI·할당량 소비 없는 결정적 회귀 검사
// 사용방법: swift test --filter AutomaticResetPingTests
import Foundation
import XCTest

/// 주입한 시계·네트워크·대기로 자동 전송 정책 검증
@MainActor
final class AutomaticResetPingTests: XCTestCase {
    func testIncompleteResponsesPreserveOnlyTheSameVerifiedDeadline() async {
        for scenario in ["awake", "sleep", "darkWake", "differentLogin", "repeatedSleep"] {
            let h = AutomaticPingHarness()
            h.before.provider = .claude
            h.before.connectionID = UUID()
            h.before.verifiedLoginID = "initial"
            h.before.primaryUsedPercent = 0
            h.before.primaryResetAt = h.clock.addingTimeInterval(60)
            let ping = h.coordinator
            ping.reconcile(states: [h.before], pingProviders: [.claude])
            if scenario != "awake" {
                ping.prepareForSleep()
                ping.reconcile(states: [h.before], pingProviders: [.claude], suspended: true)
            }
            h.clock.addTimeInterval(600)
            if scenario == "darkWake" { ping.prepareForSleep() }
            var partial = h.before
            partial.lastUpdated = h.clock
            partial.ambiguousPingQuota = true
            partial.primaryResetAt = nil
            partial.primaryUsedPercent = nil
            if scenario == "differentLogin" { partial.verifiedLoginID = "new" }
            ping.reconcile(states: [partial], pingProviders: [.claude])
            await ping.waitForPendingOperations()
            XCTAssertEqual(h.probes, 0, scenario)
            if scenario == "repeatedSleep" { ping.prepareForSleep() }
            h.after = h.before
            h.after.primaryResetAt = nil
            h.after.primaryResetObservation = .checking
            for _ in 0..<2 {
                h.clock.addTimeInterval(5)
                h.after.lastUpdated = h.clock
                ping.reconcile(states: [h.after], pingProviders: [.claude])
                await ping.waitForPendingOperations()
            }
            XCTAssertEqual(h.probes, scenario == "differentLogin" ? 0 : 1, scenario)
        }
    }

    func testOnlySleepCanCarryAFutureDeadlineAcrossNetworkLoss() async {
        for scenario in ["sleep", "networkOnly", "disable", "logout", "reconnect", "changedOrg", "unverified",
                         "alreadyExpired", "inUse", "quit", "anotherProvider", "clockBeforeDue"] {
            let h = AutomaticPingHarness()
            h.before.provider = .claude
            h.before.primaryUsedPercent = 0
            h.before.primaryResetAt = h.clock.addingTimeInterval(scenario == "alreadyExpired" ? -1 : 60)
            h.before.connectionID = UUID()
            h.before.verifiedLoginID = "org"
            let opted: Set<ProviderID> = [.claude]
            let ping = h.coordinator
            ping.reconcile(states: [h.before], pingProviders: opted)
            if scenario != "networkOnly" { ping.prepareForSleep() }
            var offline = h.before
            offline.status = .offline
            ping.reconcile(states: [offline], pingProviders: opted, suspended: true)
            if scenario == "disable" {
                ping.reconcile(states: [offline], pingProviders: [], suspended: true)
            }
            if scenario == "logout" {
                offline.status = .loginRequired
                ping.reconcile(states: [offline], pingProviders: opted, suspended: true)
            }
            if scenario == "quit" { ping.stop() }
            if scenario == "anotherProvider" {
                ping.reconcile(states: [offline], pingProviders: [.claude, .codex], suspended: true)
            }
            h.clock.addTimeInterval(scenario == "clockBeforeDue" ? 10 : 7200)
            h.after = h.before
            h.after.lastUpdated = h.clock
            h.after.primaryResetAt = nil
            h.after.primaryResetObservation = .checking
            if scenario == "inUse" { h.after.primaryUsedPercent = 1 }
            if scenario == "reconnect" { h.after.connectionID = UUID() }
            if scenario == "changedOrg" { h.after.verifiedLoginID = "other" }
            if scenario == "unverified" { h.after.verifiedLoginID = nil }
            ping.reconcile(states: [h.after], pingProviders: opted, suspended: true)
            await ping.waitForPendingOperations()
            XCTAssertEqual(h.probes, 0, scenario)
            ping.reconcile(states: [h.after], pingProviders: opted)
            await ping.waitForPendingOperations()
            h.clock.addTimeInterval(1)
            h.after.lastUpdated = h.clock
            ping.reconcile(states: [h.after], pingProviders: opted)
            await ping.waitForPendingOperations()
            XCTAssertEqual(h.probes, ["sleep", "anotherProvider"].contains(scenario) ? 1 : 0, scenario)
        }
    }

    func testLiveOrganizationVerificationCannotDisappearAtPreflight() async {
        let h = AutomaticPingHarness()
        h.before.provider = .claude
        h.after.provider = .claude
        h.before.verifiedLoginID = "verified"
        h.after.verifiedLoginID = "verified"
        h.after.primaryResetAt = nil
        var missing = h.after
        missing.verifiedLoginID = nil
        XCTAssertFalse(h.after.acceptsIdentity(of: missing))
        XCTAssertFalse(missing.acceptsIdentity(of: h.after))
        h.fresh = missing
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 0)
        missing.status = .loading
        XCTAssertTrue(missing.acceptsIdentity(of: h.after))
    }


    func testVerifiedDeadlineAfterSleepStartsAnUndatedWindowExactlyOnce() async {
        for provider in [ProviderID.codex, .claude, .antigravity] {
            for used in [0.0, 18.0] {
                let h = AutomaticPingHarness()
                h.before.provider = provider
                h.before.connectionID = UUID()
                h.before.primaryWindowMinutes = 300
                h.before.secondaryWindowMinutes = 10080
                h.before.primaryUsedPercent = used
                h.before.primaryResetAt = h.clock.addingTimeInterval(60)
                h.before.secondaryResetSegmentID = UUID()
                h.coordinator.reconcile(states: [h.before], pingProviders: [provider])
                h.clock.addTimeInterval(7_200)
                var timeout = h.before
                timeout.status = .timeout
                h.coordinator.reconcile(states: [timeout], pingProviders: [provider])
                h.after = h.before
                h.after.primaryUsedPercent = 0
                h.after.primaryResetAt = nil
                h.after.primaryResetObservation = .checking
                h.after.lastUpdated = h.clock
                h.coordinator.reconcile(states: [h.after], pingProviders: [provider])
                await h.coordinator.waitForPendingOperations()
                h.clock.addTimeInterval(5)
                h.after.lastUpdated = h.clock
                h.coordinator.reconcile(states: [h.after], pingProviders: [provider])
                await h.coordinator.waitForPendingOperations()
                XCTAssertEqual(h.probes, 1, "\(provider.rawValue), \(used)")
            }
        }
    }

    func testUnverifiedReplacedOrStaleDeadlineNeverStartsAPing() async {
        for scenario in ["moving", "stale", "newLogin", "alreadyActive", "absent", "before", "low",
                         "changedConnection", "disabled", "restarted", "pending", "ambiguous"] {
            let h = AutomaticPingHarness()
            h.before.provider = .claude
            h.before.verifiedLoginID = "original"
            h.before.primaryUsedPercent = 0
            h.before.primaryResetAt = h.clock.addingTimeInterval(120)
            h.before.secondaryWindowMinutes = 10080
            if scenario == "stale" { h.before.lastUpdated = h.clock.addingTimeInterval(-300) }
            if scenario == "moving" { h.before.primaryResetObservation = .movingObserved }
            if scenario == "pending" { h.before.isResetVerificationPending = true }
            h.coordinator.reconcile(states: [h.before], pingProviders: [.claude])
            if scenario == "disabled" { h.coordinator.reconcile(states: [h.before], pingProviders: []) }
            if scenario == "restarted" { h.coordinator.stop() }
            h.clock.addTimeInterval(scenario == "before" ? 60 : 3600)
            h.after = h.before
            h.after.primaryResetAt = nil
            h.after.lastUpdated = h.clock
            if scenario == "changedConnection" { h.after.connectionID = UUID() }
            if scenario == "newLogin" { h.after.verifiedLoginID = "other-org" }
            if scenario == "alreadyActive" { h.after.primaryResetAt = h.clock.addingTimeInterval(600) }
            if scenario == "absent" { h.after.primaryUsedPercent = nil }
            if scenario == "low" { h.after.secondaryRemainingPercent = 10 }
            if scenario == "ambiguous" { h.after.ambiguousPingQuota = true }
            h.coordinator.reconcile(states: [h.after], pingProviders: [.claude])
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.probes, 0, scenario)
        }
    }

    func testClaudePreflightHonorsFixedTimesAndDoesNotRetryBilledRequests() async {
        for scenario in ["active", "timeout", "exhausted", "missingAtPreflight", "alreadyUsed", "weeklyFixed"] {
            let h = AutomaticPingHarness()
            h.before.provider = .claude
            h.after.provider = .claude
            h.after.primaryResetAt = nil
            h.after.secondaryWindowMinutes = 10080
            if scenario == "active" { h.after.primaryResetAt = h.clock.addingTimeInterval(1_800) }
            if scenario == "timeout" { h.failures = 4 }
            if scenario == "exhausted" { h.after.secondaryRemainingPercent = 10 }
            if scenario == "missingAtPreflight" { h.fresh = h.after; h.fresh?.primaryUsedPercent = nil }
            if scenario == "alreadyUsed" { h.fresh = h.after; h.fresh?.primaryUsedPercent = 1 }
            if scenario == "weeklyFixed" {
                h.before.primaryResetAt = nil
                h.before.primaryUsedPercent = nil
                h.before.secondaryResetAt = h.clock.addingTimeInterval(-1)
                h.after.primaryUsedPercent = nil
                h.after.secondaryUsedPercent = 0
                h.after.secondaryResetObservation = .checking
            }
            h.trigger()
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.probes, scenario == "timeout" ? 1 : 0, scenario)
            XCTAssertEqual(h.alerts.count, scenario == "timeout" ? 1 : 0, scenario)
        }
    }

    func testHostEmptyOfflineScheduleCannotReplayOrSendPendingPing() async {
        for pending in [false, true] {
            let h = AutomaticPingHarness()
            h.coordinator.reconcile(states: [h.before], pingProviders: [.codex])
            if pending { h.coordinator.reconcile(states: [h.after], pingProviders: [.codex]) }
            h.coordinator.reconcile(states: [], pingProviders: [])
            h.coordinator.reconcile(states: [h.after], pingProviders: [.codex])
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.refreshes, 0)
            XCTAssertEqual(h.probes, 0)
            XCTAssertTrue(h.alerts.isEmpty)
        }
    }

    func testOfflineCancelsPendingPingAndClearsResetBaseline() async {
        for pending in [false, true] {
            let h = AutomaticPingHarness()
            h.coordinator.reconcile(states: [h.before], enabled: true)
            if pending { h.coordinator.reconcile(states: [h.after], enabled: true) }
            var offline = h.before
            offline.status = .offline
            h.coordinator.reconcile(states: [offline], enabled: true)
            h.coordinator.reconcile(states: [h.after], enabled: true)
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.refreshes, 0)
            XCTAssertEqual(h.probes, 0)
            XCTAssertTrue(h.alerts.isEmpty)
        }
    }

    func testProviderOptOutPreservesOtherBaselineAndDoesNotReplayDisabledOrStartupResets() async {
        for selected in [ProviderID.codex, .antigravity, .claude] {
            let h = AutomaticPingHarness()
            h.before.provider = selected
            h.after.provider = selected
            if selected.capabilities.resetClock == .fixed {
                var confirmed = h.after
                confirmed.primaryResetObservation = .stableObserved
                h.confirmationResult = .init(primary: .stableObserved, secondary: .stableObserved, account: confirmed,
                                             lastRefreshSucceeded: true, isCurrentAccount: true, queryCount: 1)
                h.after.primaryResetAt = nil
            }
            var otherBefore = h.before, otherAfter = h.after
            let other: ProviderID = selected == .codex ? .antigravity : .codex
            otherBefore.provider = other
            otherAfter.provider = other
            otherBefore.id = "C2"
            otherAfter.id = "C2"
            let all: Set<ProviderID> = [selected, other]
            h.coordinator.reconcile(states: [h.before, otherBefore], pingProviders: [])
            h.coordinator.reconcile(states: [h.after, otherAfter], pingProviders: all)
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.probes, 0)
            h.coordinator.reconcile(states: [h.before, otherBefore], pingProviders: all)
            h.coordinator.reconcile(states: [h.before, otherBefore], pingProviders: [selected])
            h.coordinator.reconcile(states: [h.after, otherAfter], pingProviders: [selected])
            await h.coordinator.waitForPendingOperations()
            h.coordinator.reconcile(states: [h.after, otherAfter], pingProviders: all)
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.probes, 1)
            XCTAssertTrue(h.alerts.isEmpty)
        }
    }

    func testGeminiStartsOnlyAnUnanchoredRecoveredWindowAndDoesNotRepeatOnTimeout() async {
        for outcome in ["success", "timeout", "alreadyAnchored", "low", "switched"] {
            let h = AutomaticPingHarness()
            h.before.provider = .antigravity
            h.after.provider = .antigravity
            h.after.primaryResetAt = nil
            if outcome == "timeout" { h.failures = 1 }
            if outcome == "alreadyAnchored" {
                h.after.primaryResetObservation = .stableObserved
                h.after.primaryResetAt = h.clock.addingTimeInterval(3600)
            }
            if outcome == "low" { h.after.secondaryRemainingPercent = 10 }
            if outcome == "switched" { h.after.email = "other@example.invalid" }
            h.trigger()
            await h.coordinator.waitForPendingOperations()
            h.coordinator.reconcile(states: [h.after], enabled: true)
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.probes, ["success", "timeout"].contains(outcome) ? 1 : 0, outcome)
        }
    }

    /// 주간 전용 Business의 11%→100% 회복 감지와 중복 전송 방지 검증
    func testWeeklyOnlyBusinessRecoveryFromElevenPercentSendsOnce() async {
        let h = AutomaticPingHarness()
        h.before.planType = "self_serve_business_prolite"
        h.before.primaryUsedPercent = nil
        h.before.primaryResetAt = nil
        h.before.secondaryWindowMinutes = 10080
        h.before.secondaryUsedPercent = 89
        h.before.secondaryResetAt = h.clock.addingTimeInterval(-1)
        h.after = h.before
        h.after.secondaryUsedPercent = 0
        h.after.secondaryResetAt = h.clock.addingTimeInterval(604_800)
        h.after.secondaryResetObservation = .checking
        h.after.lastUpdated = h.clock
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        h.coordinator.reconcile(states: [h.after], enabled: true)
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertEqual(h.refreshes, 1)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 주간 단독 회복 시 초기화 이후 잔량으로 판단하고 5시간 잔량 조건 유지 검증
    func testWeeklyRecoveryUsesPostResetQuotaForDualWindowAccount() async {
        for primaryUsed in [50.0, 100.0] {
            let h = AutomaticPingHarness()
            h.before.primaryResetAt = h.clock.addingTimeInterval(1_000)
            h.before.primaryUsedPercent = primaryUsed
            h.before.secondaryUsedPercent = 89
            h.before.secondaryResetAt = h.clock.addingTimeInterval(-1)
            h.after = h.before
            h.after.secondaryUsedPercent = 0
            h.after.secondaryResetAt = h.clock.addingTimeInterval(604_800)
            h.after.secondaryResetObservation = .checking
            h.after.lastUpdated = h.clock
            h.trigger()
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.probes, primaryUsed < 100 ? 1 : 0)
            XCTAssertTrue(h.alerts.isEmpty)
        }
    }

    /// 주간 전용의 잔량 경계와 5시간 정보 누락·불완전 구간의 전송 차단 검증
    func testWeeklyOnlyEligibilityRequiresExplicitWindowAndAvailableQuota() {
        let h = AutomaticPingHarness()
        var state = h.after
        state.primaryUsedPercent = nil
        state.primaryResetAt = nil
        XCTAssertFalse(AutomaticResetPingCoordinator.canSend(state))
        state.secondaryWindowMinutes = 10080
        for remaining: Double? in [nil, 0, 10, 10.001, 100] {
            state.secondaryRemainingPercent = remaining
            XCTAssertEqual(AutomaticResetPingCoordinator.canSend(state), remaining.map { $0 > 10 } ?? false)
        }
        state.primaryWindowMinutes = 300
        XCTAssertFalse(AutomaticResetPingCoordinator.canSend(state))
        state.primaryWindowMinutes = nil
        state.primaryResetAt = h.clock.addingTimeInterval(1_000)
        XCTAssertFalse(AutomaticResetPingCoordinator.canSend(state))
    }

    /// 이미 고정 관측된 새 구간에서는 추가 Ping 소비 생략 검증
    func testStableResetAtPreflightSkipsSending() async {
        let h = AutomaticPingHarness()
        var stable = h.after
        stable.primaryResetObservation = .stableObserved
        h.fresh = stable
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 0)
        XCTAssertEqual(h.refreshes, 1)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 외부 리셋권 사용도 실제 회복이 확인되면 공통 초기화 판정으로 처리
    func testExternalCreditResetIsDetectedWithoutSuppressingEvent() async {
        let h = AutomaticPingHarness()
        h.before.primaryResetAt = h.clock.addingTimeInterval(1_000)
        h.before.resetCredits = RateLimitResetCredits(availableCount: 1, credits: [
            .init(id: "fixture", expiresAt: h.clock.addingTimeInterval(86_400))
        ])
        h.after.resetCredits = RateLimitResetCredits(availableCount: 0)
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 공통 확인 상한 이후에도 전송·이전 재시도 대기를 반복하지 않는지 검증
    func testCompletedMovingConfirmationNeverResendsPing() async {
        let h = AutomaticPingHarness()
        h.confirmationResult = ResetTimeConfirmationResult(primary: .movingObserved, secondary: .stableObserved,
            account: h.after, lastRefreshSucceeded: true, isCurrentAccount: true, queryCount: 4)
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertEqual(h.refreshes, 1)
        XCTAssertTrue(h.delays.isEmpty)
        XCTAssertEqual(h.alerts.first?.title, "자동 Ping 시각 확인 미완료")
    }

    /// 최초 실행·기능 활성화 시 과거 초기화에 전송하지 않는지 검증
    func testFirstSnapshotAndEnablingOnlyEstablishBaseline() async {
        let h = AutomaticPingHarness()
        h.coordinator.reconcile(states: [h.after], enabled: false)
        h.coordinator.reconcile(states: [h.after], enabled: true)
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 0)
        XCTAssertEqual(h.refreshes, 0)
    }

    /// 확인된 초기화 1건의 한 번 전송과 동일 결과 재조회 중복 방지 검증
    func testConfirmedResetSendsOnce() async {
        let h = AutomaticPingHarness()
        h.trigger()
        h.coordinator.reconcile(states: [h.after], enabled: true)
        await h.coordinator.waitForPendingOperations()
        h.coordinator.reconcile(states: [h.after], enabled: true)
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertEqual(h.refreshes, 1)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 주간 잔량 0·10·미확인과 5시간 소진 시 전송·실패 알림 제외 검증
    func testLowUnknownAndExhaustedQuotaSuppressPingAndAlerts() async {
        for weekly: Double? in [0, 10, nil] {
            let h = AutomaticPingHarness()
            h.after.secondaryRemainingPercent = weekly
            h.trigger()
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.probes, 0)
            XCTAssertTrue(h.alerts.isEmpty)
        }
        let h = AutomaticPingHarness()
        h.before.secondaryResetAt = h.before.primaryResetAt
        h.after.secondaryUsedPercent = 0
        h.after.primaryUsedPercent = 100
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 0)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 10% 초과의 정확한 경계에서만 전송 허용 검증
    func testAboveTenPercentIsEligible() async {
        let h = AutomaticPingHarness()
        h.after.secondaryRemainingPercent = 10.001
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
    }

    /// 감지 직후 잔량이 줄면 실제 전송 전 재조회로 차단 검증
    func testPreflightRechecksQuotaBeforeSending() async {
        let h = AutomaticPingHarness()
        var fresh = h.after
        fresh.secondaryRemainingPercent = 0
        h.fresh = fresh
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.refreshes, 1)
        XCTAssertEqual(h.probes, 0)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 전송 실패 뒤 주간 잔량이 소진되면 재시도·실패 알림 제외 검증
    func testQuotaExhaustionBetweenRetriesStopsWithoutAlert() async {
        let h = AutomaticPingHarness()
        h.failures = 4
        h.onProbe = {
            var fresh = h.after
            fresh.secondaryRemainingPercent = 0
            h.fresh = fresh
        }
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 대기 중 소진이 정상 조회로 확인된 뒤 후속 조회가 실패해도 실패 알림 제외 검증
    func testObservedExhaustionCancelsEvenWhenNextRefreshFails() async {
        let h = AutomaticPingHarness()
        h.failures = 4
        h.onSleep = {
            var exhausted = h.after
            exhausted.secondaryRemainingPercent = 0
            h.coordinator.reconcile(states: [exhausted], enabled: true)
            exhausted.status = .error
            h.fresh = exhausted
        }
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    func testPartialReadingCancelsPendingAutomaticPreflight() async {
        let h = AutomaticPingHarness()
        h.before.provider = .claude
        h.after.provider = .claude
        h.after.primaryResetAt = nil
        h.trigger()
        XCTAssertTrue(h.coordinator.stillNeedsPing(h.after))
        var partial = h.after
        partial.ambiguousPingQuota = true
        h.coordinator.reconcile(states: [partial], enabled: true)
        XCTAssertFalse(h.coordinator.stillNeedsPing(h.after))
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 0)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 최신 할당량 조회가 계속 실패하면 Ping 미전송과 최종 실패 1회 검증
    func testPreflightFailuresNeverSendPingAndNotifyOnce() async {
        let h = AutomaticPingHarness()
        var failed = h.after
        failed.status = .error
        h.fresh = failed
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.refreshes, 4)
        XCTAssertEqual(h.probes, 0)
        XCTAssertEqual(h.alerts.count, 1)
    }

    /// 5시간·주간 동시 초기화를 계정 1회 전송으로 합치는지 검증
    func testSimultaneousWindowsShareOnePing() async {
        let h = AutomaticPingHarness()
        h.before.secondaryResetAt = h.before.primaryResetAt
        h.after.secondaryUsedPercent = 0
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
    }

    /// 단순 이동 시각과 오래된 결과는 초기화로 취급하지 않는지 검증
    func testMovingAndStaleSnapshotsDoNotSend() async {
        let h = AutomaticPingHarness()
        h.before.primaryResetObservation = .movingObserved
        h.after.primaryUsedPercent = h.before.primaryUsedPercent
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 0)
        let stale = AutomaticPingHarness()
        stale.after.lastUpdated = stale.clock.addingTimeInterval(-120)
        stale.trigger()
        await stale.coordinator.waitForPendingOperations()
        XCTAssertEqual(stale.probes, 0)
    }

    /// 최초 실패 뒤 3회 순차 재시도로 네 번째 성공 시 알림 제외 검증
    func testThreeRetriesThenSuccess() async {
        let h = AutomaticPingHarness()
        h.failures = 3
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 4)
        XCTAssertEqual(h.delays, [5, 15, 30])
        XCTAssertTrue(h.alerts.isEmpty)
    }

    func testLaunchedPingWithoutAValidReplyNeverResends() async {
        for error in [UsageWindowProbeFailureCategory.emptyResponse, .malformedOutput, .commandFailure, .timeout] {
            let h = AutomaticPingHarness()
            h.failures = 4
            h.failureCategory = error
            h.didLaunch = true
            h.trigger()
            await h.coordinator.waitForPendingOperations()
            XCTAssertEqual(h.probes, 1)
            XCTAssertEqual(h.alerts.count, 1)
            XCTAssertEqual(h.alerts.first?.body.contains(error.displayReason), true)
            XCTAssertTrue(h.delays.isEmpty)
        }
    }

    /// 네 번 실패 시 재시도 종료 및 실패 알림 1회 검증
    func testExhaustedRetriesNotifyOnce() async {
        let h = AutomaticPingHarness()
        h.failures = 4
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 4)
        XCTAssertEqual(h.alerts.count, 1)
        XCTAssertEqual(h.alerts.first?.title, "할당량 자동 Ping 실패")
    }

    /// 인증·미지원 모델 등 영구 오류는 추가 소비 없이 즉시 실패 안내 검증
    func testPermanentFailureDoesNotRetry() async {
        let h = AutomaticPingHarness()
        h.failureCategory = .authenticationFailure
        h.failures = 4
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertTrue(h.delays.isEmpty)
        XCTAssertEqual(h.alerts.count, 1)
    }

    /// 수동 Ping 실행 중에는 중복 전송·재시도·실패 알림 제외 검증
    func testAlreadyRunningDoesNotRetryOrNotify() async {
        let h = AutomaticPingHarness()
        h.failureCategory = .alreadyRunning
        h.failures = 4
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertTrue(h.delays.isEmpty)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// Ping 성공 후 조회 실패 시 Ping 반복 없이 조회만 재시도 검증
    func testSuccessfulPingIsNeverRepeatedForRefreshFailure() async {
        let h = AutomaticPingHarness()
        h.confirmationFails = true
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertEqual(h.refreshes, 2)
        XCTAssertEqual(h.delays, [5])
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 사용자 수동 사용이 먼저 시작되면 추가 Ping을 생략하는지 검증
    func testManualUsageWinsBeforeAutomaticSend() async {
        let h = AutomaticPingHarness()
        var fresh = h.after
        fresh.primaryUsedPercent = 1
        h.fresh = fresh
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 0)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 대기 중 체크 해제 시 추가 재시도·실패 알림 취소 검증
    func testDisablingDuringRetryCancelsRemainingWork() async {
        let h = AutomaticPingHarness()
        h.failures = 4
        h.onSleep = { h.coordinator.reconcile(states: [h.after], enabled: false) }
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 전송 중 계정 세대가 바뀌면 이전 계정 응답·알림 폐기 검증
    func testUnverifiedTimeoutOnlyRetriesAfterCheckingIdentityAgain() async {
        let h = AutomaticPingHarness()
        h.failures = 1
        h.onProbe = {
            guard h.probes == 1 else { return }
            h.coordinator.reconcile(states: [AccountState(id: "C1", status: .timeout)], enabled: true)
        }
        h.onSleep = { h.coordinator.reconcile(states: [h.after], enabled: true) }
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.delays, [5])
        XCTAssertEqual(h.refreshes, 2)
        XCTAssertEqual(h.probes, 2)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    func testAccountChangeDiscardsLateResult() async {
        let h = AutomaticPingHarness()
        h.failures = 4
        h.onProbe = {
            var replacement = h.after
            replacement.configurationGeneration += 1
            h.coordinator.reconcile(states: [replacement], enabled: true)
        }
        h.trigger()
        await h.coordinator.waitForPendingOperations()
        XCTAssertEqual(h.probes, 1)
        XCTAssertTrue(h.alerts.isEmpty)
    }

    /// 주간 소진 중 조기 5시간 알림 제외 및 주간 알림 보존 검증
    func testEarlyResetNotificationFilterPreservesWeeklyWindow() {
        let primary = EarlyQuotaReset(accountID: "C1", windows: [.primary])
        XCTAssertNil(primary.suppressingUnavailablePrimary(weeklyRemaining: 0))
        let both = EarlyQuotaReset(accountID: "C1", windows: [.primary, .secondary])
        XCTAssertEqual(both.suppressingUnavailablePrimary(weeklyRemaining: 0)?.windows, [.secondary])
        XCTAssertEqual(primary.suppressingUnavailablePrimary(weeklyRemaining: 1)?.windows, [.primary])
    }
}

/// 초기화 이전·이후 스냅샷과 실제 소비 없는 전송 결과 fixture
@MainActor
private final class AutomaticPingHarness {
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var before: AccountState
    var after: AccountState
    var fresh: AccountState?
    var probes = 0
    var refreshes = 0
    var failures = 0
    var didLaunch = false
    var failureCategory: UsageWindowProbeFailureCategory = .timeout
    var confirmationFails = false
    var confirmationResult: ResetTimeConfirmationResult?
    var alerts: [QuotaResetAlert] = []
    var delays: [TimeInterval] = []
    var onSleep: (() -> Void)?
    var onProbe: (() -> Void)?

    /// 고정 시계와 순차 전송·재조회 기록 연결
    lazy var coordinator = AutomaticResetPingCoordinator(
        refresh: { [unowned self] _ in
            refreshes += 1
            var result = fresh ?? after
            if probes > 0 && probes > failures {
                result.primaryResetObservation = .stableObserved
                result.secondaryResetObservation = .stableObserved
            }
            return result
        },
        probe: { [unowned self] account in
            probes += 1
            onProbe?()
            let failed = probes <= failures
            var refreshed = fresh ?? after
            refreshed.primaryResetObservation = .stableObserved
            refreshed.secondaryResetObservation = .stableObserved
            return UsageWindowProbePresentationResult(
                result: UsageWindowProbeResult(accountID: account.id, status: failed ? .failure : .success,
                    startedAt: clock, completedAt: clock, failureCategory: failed ? failureCategory : nil,
                    executedAt: !failed || didLaunch ? clock : nil),
                quotaRefreshSucceeded: !failed && !confirmationFails,
                refreshedAccount: failed || confirmationFails ? nil : refreshed,
                resetConfirmation: confirmationResult
            )
        },
        notify: { [unowned self] alert in alerts.append(alert) },
        now: { [unowned self] in clock },
        sleep: { [unowned self] seconds in delays.append(seconds); onSleep?() }
    )

    /// 정상 사용 중인 안정 시각과 초기화 직후 사용량 0 구성
    init() {
        before = AccountState(id: "C1", email: "fixture@example.invalid", planType: "plus",
            primaryUsedPercent: 80, secondaryUsedPercent: 20,
            primaryResetAt: clock.addingTimeInterval(-1), secondaryResetAt: clock.addingTimeInterval(604_800),
            lastUpdated: clock.addingTimeInterval(-5), status: .normal)
        before.primaryResetObservation = .stableObserved
        before.secondaryResetObservation = .stableObserved
        after = before
        after.primaryUsedPercent = 0
        after.primaryResetAt = clock.addingTimeInterval(18_000)
        after.lastUpdated = clock
        after.primaryResetObservation = .checking
    }

    /// 초기 기준 수집 이후 실제 초기화 상태 적용
    func trigger() {
        coordinator.reconcile(states: [before], enabled: true)
        coordinator.reconcile(states: [after], enabled: true)
    }
}
