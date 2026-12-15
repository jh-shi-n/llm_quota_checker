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
        return expected.ownerKey == result.ownerKey && expected.email == result.email && expected.planType == result.planType
    }
}
