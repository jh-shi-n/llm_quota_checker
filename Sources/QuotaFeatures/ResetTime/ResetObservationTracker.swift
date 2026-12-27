import Foundation
import QuotaCore

/// Private observations survive a transient failure but never populate an unverified display.
struct ResetObservationTracker {
    private var resetHistories: [String: ResetHistory] = [:]
    /// 실제 실행 중 수집한 정상 응답만 초기화 감지 기준으로 사용
    private var resetBaselines: [String: AccountSnapshot] = [:]

    /// 동일 슬롯의 계정·구독 변경 시 관측 이력을 분리하는 식별 정보
    private struct ResetHistory {
        let email: String?
        let planType: String?
        var trackers: [String: ResetTimeTracker] = [:]
        var lastUptime: TimeInterval?
        var lastObservedAt: Date?
    }

    mutating func invalidate(_ id: String) {
        resetHistories[id] = nil
        resetBaselines[id] = nil
    }

    mutating func observe(_ state: inout AccountSnapshot, previous displayed: AccountSnapshot,
                          now: Date, uptime: TimeInterval, interval: Int)
        -> (staleBaseline: AccountSnapshot?, changes: [QuotaResetChange]) {
        var changes: [QuotaResetChange] = []
        if state.status == .normal {
            if state.ambiguousPingQuota {
                if let prior = resetBaselines[state.id], !prior.acceptsIdentity(of: state) {
                    invalidate(state.id)
                }
                return (nil, [])
            }
            var history = resetHistories[state.id]
            if history?.email != state.email || history?.planType != state.planType {
                history = nil
            }
            var current = history ?? ResetHistory(email: state.email, planType: state.planType)
            let maximumGap = max(900, Double(interval) * 120 + 30)
            if let updated = state.lastUpdated,
               abs(updated.timeIntervalSince(now)) <= 30 {
                let clockChanged: Bool
                if let wall = current.lastObservedAt, let monotonic = current.lastUptime {
                    clockChanged = uptime < monotonic || abs(now.timeIntervalSince(wall) - (uptime - monotonic)) > ResetTimeTracker.tolerance
                } else { clockChanged = false }
                if clockChanged {
                    current.trackers.removeAll()
                }
                if let previous = resetBaselines[state.id], let previousUpdated = previous.lastUpdated,
                   AccountIdentityGuard.accept(state, for: previous) {
                    guard updated > previousUpdated || clockChanged else {
                        return (previous, [])
                    }
                    let elapsed = updated.timeIntervalSince(previousUpdated)
                    let clockConsistent = current.lastUptime.map { abs((uptime - $0) - elapsed) <= ResetTimeTracker.tolerance } ?? true
                    if elapsed > 0, elapsed <= maximumGap, clockConsistent, !clockChanged {
                        changes = QuotaResetChange.detect(previous: previous, current: state, now: now)
                    }
                }
                for change in changes {
                    let tracker = ResetTimeTracker()
                    current.trackers[change.window.rawValue] = tracker
                    DiagnosticLogContext.record(.quotaResetDetected, accountID: state.id, fields: [
                        .window: .identifier(change.window.rawValue), .cause: .identifier(change.cause.rawValue),
                        .reason: .identifier(change.kind.rawValue),
                        .segmentID: .identifier(tracker.segmentID.uuidString)
                    ])
                }
                let retainEvidence = !clockChanged && displayed.acceptsIdentity(of: state)
                current.trackers = current.trackers.filter { state.observations[$0.key] != nil }
                for (id, var window) in state.observations {
                    let valid = window.resetAt.map { $0.timeIntervalSince1970.isFinite && $0 > now } == true
                    let direct = state.provider.capabilities.usesCurrentLogin || (id != "primary" && id != "secondary")
                    if direct, state.provider.capabilities.resetClock == .fixed {
                        window.resetObservation = valid ? .stableObserved : .checking
                    } else {
                        var tracker = current.trackers[id] ?? ResetTimeTracker()
                        window.resetObservation = tracker.observe(resetAt: window.resetAt, observedAt: updated,
                                                                  uptime: uptime, maximumGap: maximumGap)
                        window.resetSegmentID = valid ? tracker.segmentID : nil
                        current.trackers[id] = tracker
                    }
                    let unchanged = retainEvidence && !changes.contains { $0.window.rawValue == id }
                    window.resetEvidence = Self.resetEvidence(
                        resetAt: window.resetAt, observation: &window.resetObservation,
                        previous: unchanged ? displayed.observations[id]?.resetEvidence : nil,
                        observedAt: updated, now: now
                    )
                    state.observations[id] = window
                }
                state.resetChanges = changes
                current.lastUptime = uptime
                current.lastObservedAt = now
                Self.recordObservation(state, previous: resetBaselines[state.id])
                resetHistories[state.id] = current
                resetBaselines[state.id] = state
            } else {
                resetHistories[state.id] = nil
            }
        } else {
            if AccountSnapshotStore.shouldPreservePreviousSnapshot(for: state.status), state.email != nil,
               state.acceptsIdentity(of: displayed), state.codexUsageAccess?.isBlocked != true {
                if var retained = resetHistories[state.id] {
                    retained.trackers.removeAll()
                    resetHistories[state.id] = retained
                }
                for (id, window) in state.observations {
                    guard let reset = window.resetAt, reset > now,
                          let old = displayed.observations[id], reset == old.resetAt else { continue }
                    state.observations[id]?.resetObservation = old.resetObservation
                    state.observations[id]?.resetSegmentID = old.resetSegmentID
                    state.observations[id]?.resetEvidence = old.resetEvidence
                }
            } else if AccountSnapshotStore.shouldPreservePreviousSnapshot(for: state.status),
                      state.codexUsageAccess?.isBlocked != true,
                      let baseline = resetBaselines[state.id],
                      state.configurationGeneration == baseline.configurationGeneration,
                      state.connectionID == baseline.connectionID,
                      state.provider == baseline.provider,
                      state.email == nil || (state.email == baseline.email
                          && (state.planType == nil || state.planType == baseline.planType)) {
                // Keep the baseline private. The next successful observation must match its
                // generation, email, plan and time bounds before a reset can be reported.
                resetHistories[state.id] = nil
            } else {
                resetHistories[state.id] = nil
                resetBaselines[state.id] = nil
            }
        }
        return (nil, changes)
    }

    /// 같은 계정·미래 시각의 이전 근거 유지 및 새 고정 관측 보관
    private static func resetEvidence(
        resetAt: Date?, observation: inout ResetTimeObservation,
        previous: ResetTimeEvidence?, observedAt: Date, now: Date
    ) -> ResetTimeEvidence? {
        if observation == .stableObserved, let resetAt {
            return ResetTimeEvidence(resetAt: resetAt, observedAt: observedAt)
        }
        if observation == .checking, let previous, previous.matches(resetAt, now: now) {
            observation = .stableObserved
            return previous
        }
        return nil
    }

    /// 민감 정보 없이 한도별 관측 구간·상태·간격·전후 시각 기록
    static func recordObservation(_ current: AccountSnapshot, previous: AccountSnapshot?) {
        for window: EarlyQuotaReset.Window in [.primary, .secondary] {
            let primary = window == .primary
            let segment = primary ? current.primaryResetSegmentID : current.secondaryResetSegmentID
            var fields = DiagnosticLogContext.resetFields(before: previous, after: current)
            fields[.window] = .identifier(window.rawValue)
            fields[.observation] = .identifier((primary ? current.primaryResetObservation : current.secondaryResetObservation).rawValue)
            if let segment { fields[.segmentID] = .identifier(segment.uuidString) }
            if let previousUpdated = previous?.lastUpdated, let updated = current.lastUpdated {
                fields[.durationMS] = .integer(Int(max(0, updated.timeIntervalSince(previousUpdated)) * 1000))
            }
            DiagnosticLogContext.record(.resetObservationUpdated, accountID: current.id, fields: fields)
        }
    }

}
