import Foundation
import QuotaCore
import WebKit

@MainActor
private final class DashboardNavigation: NSObject, WKNavigationDelegate {
    private let page: URL
    private(set) var failure: Error?

    init(page: URL) { self.page = page }

    /// 정책에 따른 취소 이후의 WebKit 오류보다 최초 원인 우선
    private func recordFailure(_ error: Error) {
        if failure == nil { failure = error }
    }

    func accepts(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.host == page.host, url.port == page.port,
              url.user == nil, url.password == nil else { return false }
        return url.path == page.path || url.path == page.path + "/"
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == true else { return .cancel }
        guard accepts(action.request.url) else {
            recordFailure(URLError(.unsupportedURL))
            return .cancel
        }
        return .allow
    }

    /// 상태 페이지 외 이동과 정상 HTML 응답이 아닌 경우의 조기 종료
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame else { return .cancel }
        guard let http = response.response as? HTTPURLResponse, accepts(http.url),
              (200..<300).contains(http.statusCode), http.mimeType == "text/html" else {
            recordFailure(URLError(.badServerResponse))
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        recordFailure(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        recordFailure(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        recordFailure(URLError(.cannotLoadFromNetwork))
    }
}

/// AI Studio publishes one current summary above three historical timelines. A resolved incident
/// in the timeline must not change today's status. No API key, CLI data or browsing session is used.
public enum GeminiAPIStatus: String, Sendable {
    case operational
    case degraded = "degraded_performance"
    case partial = "partial_outage"
    case outage = "major_outage"
    case maintenance = "under_maintenance"
    case incident = "incident_reported"

    public struct Report: Sendable {
        public let status: GeminiAPIStatus
        public let services: [String]
    }

    static func parse(_ data: Data) throws -> Report {
        struct Dashboard: Decodable {
            let classes: [String]
            let headline: String
            let components: [String]
        }
        let page = try JSONDecoder().decode(Dashboard.self, from: data)
        let headline = page.headline.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let services = page.components.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let names = Set(services)
        guard ["API", "Multimodal Live API", "Google AI Studio"].allSatisfy(names.contains),
              names.count == services.count, services.count <= 32,
              services.allSatisfy({ !$0.isEmpty && $0.count <= 96 && !$0.contains(where: \.isNewline) }),
              !headline.isEmpty, headline.count < 256 else { throw URLError(.cannotParseResponse) }
        return Report(status: try status(headline: headline, classes: page.classes), services: services)
    }

    private static func status(headline: String, classes: [String]) throws -> Self {
        if classes.contains("operational") {
            guard headline == "all systems operational" else { throw URLError(.cannotParseResponse) }
            return .operational
        }
        // 해결·부정 문구와 알 수 없는 양식은 진행 중인 장애로 해석하지 않음
        let inactive = #"\b(no longer|not experiencing|resolved|completed|restored|all systems operational)\b"#
        let negated = #"\b(no|not|zero|without) (?:\w+ ){0,2}(incidents?|outages?|issues?|disruptions?|maintenance|degraded|elevated error rates?|investigating)\b"#
        guard headline.range(of: inactive, options: .regularExpression) == nil,
              headline.range(of: negated, options: .regularExpression) == nil
        else { throw URLError(.cannotParseResponse) }
        if headline.contains("major outage") { return .outage }
        if headline.contains("partial outage") { return .partial }
        if headline.contains("degraded") { return .degraded }
        if headline.contains("maintenance") { return .maintenance }
        let alert = #"\b(incidents?|outages?|disruptions?|issues?|investigating|elevated error rates?)\b"#
        if headline.range(of: alert, options: .regularExpression) != nil {
            return .incident
        }
        throw URLError(.cannotParseResponse)
    }

    @MainActor public static func fetch() async throws -> Report {
        guard let page = ProviderDescriptor.antigravity.capabilities.serviceStatusURL else {
            throw URLError(.badURL)
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 720), configuration: configuration)
        let navigation = DashboardNavigation(page: page)
        view.navigationDelegate = navigation
        defer { view.stopLoading() }
        view.load(URLRequest(url: page.appending(queryItems: [.init(name: "hl", value: "en")]),
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12))
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(350))
            if let failure = navigation.failure { throw failure }
            guard !view.isLoading, navigation.accepts(view.url) else { continue }
            let value = try await view.evaluateJavaScript("""
                (() => {
                    const status = document.querySelector('.status.status-large');
                    const title = status?.querySelector('.status-content');
                    const rows = Array.from(document.querySelectorAll('.dashboards-container .label-text'));
                    if (!title || !rows.length || !rows.every(row =>
                        row.parentElement?.querySelector('ms-status-dashboard .timeline-day'))) return null;
                    return JSON.stringify({
                        classes: Array.from(status.classList),
                        headline: title.innerText.trim(),
                        components: rows.map(row => row.innerText.trim())
                    });
                })()
                """, in: nil, contentWorld: .defaultClient)
            try Task.checkCancellation()
            // The SPA can render its skeleton before populating the component names and status.
            if let json = value as? String, json.utf8.count < 4096,
               let status = try? parse(Data(json.utf8)) { return status }
        }
        throw URLError(.timedOut)
    }
}
