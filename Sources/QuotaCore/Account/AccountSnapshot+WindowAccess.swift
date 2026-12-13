import Foundation

extension AccountSnapshot {
    public var isPrimaryResetVerificationPending: Bool {
        get { observations["primary", default: WindowObservation()].resetVerificationPending }
        set { observations["primary", default: WindowObservation()].resetVerificationPending = newValue }
    }
    public var isSecondaryResetVerificationPending: Bool {
        get { observations["secondary", default: WindowObservation()].resetVerificationPending }
        set { observations["secondary", default: WindowObservation()].resetVerificationPending = newValue }
    }
    public var primaryResetAt: Date? {
        get { observations["primary", default: WindowObservation()].resetAt }
        set { observations["primary", default: WindowObservation()].resetAt = newValue }
    }
    public var secondaryResetAt: Date? {
        get { observations["secondary", default: WindowObservation()].resetAt }
        set { observations["secondary", default: WindowObservation()].resetAt = newValue }
    }
    public var primaryWindowMinutes: Double? {
        get { observations["primary", default: WindowObservation()].windowMinutes }
        set { observations["primary", default: WindowObservation()].windowMinutes = newValue }
    }
    public var secondaryWindowMinutes: Double? {
        get { observations["secondary", default: WindowObservation()].windowMinutes }
        set { observations["secondary", default: WindowObservation()].windowMinutes = newValue }
    }
    public var primaryResetObservation: ResetTimeObservation {
        get { observations["primary", default: WindowObservation()].resetObservation }
        set { observations["primary", default: WindowObservation()].resetObservation = newValue }
    }
    public var secondaryResetObservation: ResetTimeObservation {
        get { observations["secondary", default: WindowObservation()].resetObservation }
        set { observations["secondary", default: WindowObservation()].resetObservation = newValue }
    }
    public var primaryResetEvidence: ResetTimeEvidence? {
        get { observations["primary", default: WindowObservation()].resetEvidence }
        set { observations["primary", default: WindowObservation()].resetEvidence = newValue }
    }
    public var secondaryResetEvidence: ResetTimeEvidence? {
        get { observations["secondary", default: WindowObservation()].resetEvidence }
        set { observations["secondary", default: WindowObservation()].resetEvidence = newValue }
    }
    public var primaryResetSegmentID: UUID? {
        get { observations["primary", default: WindowObservation()].resetSegmentID }
        set { observations["primary", default: WindowObservation()].resetSegmentID = newValue }
    }
    public var secondaryResetSegmentID: UUID? {
        get { observations["secondary", default: WindowObservation()].resetSegmentID }
        set { observations["secondary", default: WindowObservation()].resetSegmentID = newValue }
    }
    package var normalizedPrimaryUsedPercent: Double? {
        get { observations["primary", default: WindowObservation()].usedPercent }
        set { observations["primary", default: WindowObservation()].usedPercent = newValue }
    }
    package var normalizedSecondaryUsedPercent: Double? {
        get { observations["secondary", default: WindowObservation()].usedPercent }
        set { observations["secondary", default: WindowObservation()].usedPercent = newValue }
    }
    /// The rolling five-hour quota reported as `rateLimits.primary`.
    public var primaryUsedPercent: Double? {
        get { normalizedPrimaryUsedPercent }
        set { normalizedPrimaryUsedPercent = newValue.map(Self.clampPercent) }
    }

    public var primaryRemainingPercent: Double? {
        get { normalizedPrimaryUsedPercent.map { Self.clampPercent(100 - $0) } }
        set { normalizedPrimaryUsedPercent = Self.usedPercent(fromRemaining: newValue) }
    }

    /// The overall quota reported as `rateLimits.secondary`.
    public var secondaryUsedPercent: Double? {
        get { normalizedSecondaryUsedPercent }
        set { normalizedSecondaryUsedPercent = newValue.map(Self.clampPercent) }
    }

    public var secondaryRemainingPercent: Double? {
        get { normalizedSecondaryUsedPercent.map { Self.clampPercent(100 - $0) } }
        set { normalizedSecondaryUsedPercent = Self.usedPercent(fromRemaining: newValue) }
    }

    public var fiveHourRemainingPercent: Double? { primaryRemainingPercent }
    public var overallRemainingPercent: Double? { secondaryRemainingPercent }

    /// Compatibility aliases for callers and persisted payloads created before
    /// primary/secondary quotas were modeled separately.
    public var usedPercent: Double? {
        get { primaryUsedPercent }
        set {
            primaryUsedPercent = newValue
            secondaryUsedPercent = newValue
        }
    }

    public var remainingPercent: Double? {
        get { primaryRemainingPercent }
        set {
            primaryRemainingPercent = newValue
            secondaryRemainingPercent = newValue
        }
    }

    public var resetAt: Date? {
        get { primaryResetAt }
        set { primaryResetAt = newValue }
    }

}
