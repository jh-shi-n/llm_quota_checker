import QuotaCore

@MainActor
public final class ResetTimeService {
    private let schedule: QuotaResetScheduler
    private let automatic: AutomaticResetPingCoordinator
    private let confirmation: ResetTimeConfirmationService
    private var stopped = false

    public init(checks: QuotaRefreshCoordinator, probe: @escaping UsageWindowProbeRunner,
                scheduled: @escaping @MainActor (QuotaResetAlert) async -> Void,
                failed: @escaping @MainActor (QuotaResetAlert) async -> Void) {
        let observe: @MainActor (String) async -> AccountSnapshot? = { id in
            guard await checks.observe(accountID: id) != .superseded else { return nil }
            return checks.current(id)
        }
        schedule = QuotaResetScheduler(refresh: { id in
            await checks.refreshForBoundary(accountID: id)
        }, notify: scheduled)
        automatic = AutomaticResetPingCoordinator(refresh: observe, probe: probe, notify: failed)
        confirmation = ResetTimeConfirmationService(refresh: observe, current: checks.current)
    }

    public func start() { if !stopped { schedule.start() } }

    public func prepareForSleep() { if !stopped { automatic.prepareForSleep() } }

    public func reconcile(states: [AccountSnapshot], reminderMinutes: Int, pingProviders: Set<ProviderID>,
                          online: Bool = true, starting: Bool = false) {
        guard !stopped else { return }
        schedule.reconcile(states: online ? states : [], reminderMinutes: reminderMinutes)
        automatic.reconcile(states: states, pingProviders: pingProviders, suspended: !online || starting)
    }

    public func tick() async { if !stopped { await schedule.tick() } }
    public func stillNeedsPing(_ state: AccountSnapshot) -> Bool { !stopped && automatic.stillNeedsPing(state) }
    public func confirm(_ state: AccountSnapshot) async -> ResetTimeConfirmationResult { await confirmation.confirm(state) }
    public func stop() {
        stopped = true
        schedule.stop()
        automatic.stop()
    }
}
