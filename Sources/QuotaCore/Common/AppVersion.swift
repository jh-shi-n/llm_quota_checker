import Foundation
/// 앱 번들과 소스 실행의 일관된 버전 표시
public enum AppVersion {
    public static var isLocalTest: Bool {
        Bundle.main.bundleIdentifier == "com.jh-shi-n.codexquotamonitor.localtest"
    }
    public static var dataFolder: String { isLocalTest ? "CodexQuotaMonitor-test" : "CodexQuotaMonitor" }
    public static let fallback = "0.8.2"
    public static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? fallback
    }
    public static var build: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }
    public static var display: String { display(version: current, build: build) }

    /// 테스트 접미사를 보존한 버전·빌드 번호 및 누락 상태 표시
    public static func display(version: String, build: String?) -> String {
        "\(version) (빌드 \(build ?? "미제공"))"
    }
}
