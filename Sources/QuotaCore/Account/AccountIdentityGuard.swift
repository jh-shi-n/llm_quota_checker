import Foundation

public enum AccountIdentityGuard {
    public static func accept(_ result: AccountSnapshot, for expected: AccountSnapshot,
                              allowInitialIdentity: Bool = false) -> Bool {
        guard expected.id == result.id, expected.provider == result.provider,
              expected.connectionID == result.connectionID,
              expected.configurationGeneration == result.configurationGeneration else { return false }
        if allowInitialIdentity && expected.status == .loading && expected.email == nil && expected.planType == nil {
            return true
        }
        if expected.provider.capabilities.requiresQuotaOwner, expected.quotaOwnerID != result.quotaOwnerID {
            return false
        }
        // Loading and timeout placeholders have no live organization identity.
        // Two successful reads must agree, including whether verification was present.
        if expected.status == .normal && result.status == .normal,
           expected.verifiedLoginID != result.verifiedLoginID {
            return false
        }
        return expected.email == result.email && expected.planType == result.planType
    }
}
