import QuotaCore
import QuotaInfrastructure
import ProviderCodex
import ProviderClaude
import Foundation
extension DiagnosticLogContext {
    /// 원문 출력·경로 저장 없이 최대 2초 동안 CLI 버전 확인
    public static func recordCLIVersion() {
        let logger = Self.active
        for provider in [AccountProvider.codex, .claude] {
            DispatchQueue.global(qos: .utility).async {
                let executable = provider == .codex ? CodexLocator().locate() : ClaudeCLI.locate()
                recordCLIVersion(provider: provider, executable: executable, logger: logger)
            }
        }
    }

}
