import Foundation
import UserNotifications

/// One action mapping for the menu bar and Notification Center. Responses never trigger installation.
package enum AppUpdateNotification {
    static let categoryID = "app.update.available"
    private static let prefix = categoryID + "."

    package static func identifier(for version: String) -> String { prefix + version }

    package static var category: UNNotificationCategory {
        let actions = AppUpdateNoticeAction.allCases.map { action in
            UNNotificationAction(identifier: action.rawValue, title: action.title,
                                 options: action == .open ? [.foreground] : [])
        }
        return UNNotificationCategory(identifier: categoryID, actions: actions, intentIdentifiers: [])
    }

    package static func request(for version: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "LLM Quota Checker \(version) 업데이트"
        content.body = "설정에서 변경 사항을 확인하고 업데이트를 설치할 수 있습니다."
        content.categoryIdentifier = categoryID
        return UNNotificationRequest(identifier: identifier(for: version), content: content, trigger: nil)
    }

    package static func response(identifier: String, category: String, actionID: String) -> (String, AppUpdateNoticeAction)? {
        guard category == categoryID, identifier.hasPrefix(prefix) else { return nil }
        let version = String(identifier.dropFirst(prefix.count))
        guard ReleaseVersion(version)?.text == version else { return nil }
        let action = actionID == UNNotificationDefaultActionIdentifier ? .open : AppUpdateNoticeAction(rawValue: actionID)
        return action.map { (version, $0) }
    }
}
