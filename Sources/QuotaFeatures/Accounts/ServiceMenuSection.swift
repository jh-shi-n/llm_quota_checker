import Foundation
import QuotaCore

/// Show the current login without passing commands, folder paths or session titles to the popover.
public struct ServiceMenuSection: Identifiable, Equatable, Sendable {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: String
        public let displayName: String
        public let verified: Bool
        public let email: String?
        public let activity: String?
    }

    public let id: ProviderID
    public private(set) var accounts: [Entry]
    public let enabled: Bool?
    public var pingText: String? { enabled.map { $0 ? "On" : "Off" } }

    static func sections(
        slots: [Slot], states: [AccountSnapshot], snapshots: [String: SessionActivitySnapshot],
        now: Date, pingEnabled: (ProviderID) -> Bool
    ) -> [Self] {
        var result = [Self]()
        for slot in slots {
            guard let connection = slot.connection, connection.isVisible else { continue }
            let provider = connection.provider
            let id = "C\(slot.index)"
            let state = states.first { $0.id == id && $0.connectionID == connection.id && $0.provider == provider }
            let verified = state?.status == .normal
            // In-flight and offline snapshots may still contain the previous login.
            let email = verified ? state?.email?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let snapshot = snapshots[id]
            let entry = Entry(id: id, displayName: AccountDisplayName.resolved(connection.displayName, slotID: id),
                              verified: verified, email: email?.isEmpty == false ? email : nil,
                              activity: verified && snapshot?.accountID == id ? activity(snapshot, at: now) : nil)
            if let index = result.firstIndex(where: { $0.id == provider }) {
                result[index].accounts.append(entry)
            } else {
                let enabled = provider.capabilities.windowAnchorPing ? pingEnabled(provider) : nil
                result.append(Self(id: provider, accounts: [entry], enabled: enabled))
            }
        }
        return result
    }

    private static func activity(_ snapshot: SessionActivitySnapshot?, at now: Date) -> String? {
        guard let snapshot, snapshot.state == .available else { return nil }
        let working = snapshot.sessions.filter { $0.isActive && $0.status == .working && $0.isRecent(at: now) }
        guard let session = working.first else { return nil }
        if working.count > 1 { return "현재 작업 \(working.count)개 진행 중" }
        let category = SessionActivityOperationCategory.normalize(raw: session.activeOperation)
            .flatMap(SessionActivityOperationCategory.init(rawValue:))
        switch category {
        case .command: return "현재 명령 실행 중"
        case .fileChange: return "현재 파일 수정 작업 진행 중"
        case .review: return "현재 검토 작업 진행 중"
        case .tool: return "현재 도구 실행 중"
        case .agent: return "현재 에이전트 작업 진행 중"
        case nil: return "현재 작업 진행 중"
        }
    }
}

public struct ServiceMenuState: Equatable, Sendable {
    public let sections: [ServiceMenuSection]
    public let canAdd: Bool
    public let hasAccounts: Bool
    public let needsConfirmation: Bool

    public init(slots: [Slot], displayOrder: [String] = [], states: [AccountSnapshot], snapshots: [String: SessionActivitySnapshot],
                now: Date = Date(), pingEnabled: (ProviderID) -> Bool) {
        let count = slots.filter { !$0.path.isEmpty }.count
        hasAccounts = count > 0
        canAdd = count < SlotLayout.capacity
        needsConfirmation = slots.contains { $0.pendingPath != nil }
        let ordered = slots.sorted {
            (displayOrder.firstIndex(of: "C\($0.index)") ?? Int.max) <
                (displayOrder.firstIndex(of: "C\($1.index)") ?? Int.max)
        }
        sections = ServiceMenuSection.sections(slots: ordered, states: states, snapshots: snapshots,
                                               now: now, pingEnabled: pingEnabled)
    }
}
