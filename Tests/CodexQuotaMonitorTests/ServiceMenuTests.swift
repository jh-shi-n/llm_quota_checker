import Foundation
import XCTest
@testable import QuotaCore
@testable import QuotaFeatures
@testable import QuotaUI

final class ServiceMenuTests: XCTestCase {
    @MainActor
    func testMenuUsesOriginalTemplateAtStatusBarSize() throws {
        let image = try XCTUnwrap(AppBranding.menuBarIcon())
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, CGSize(width: 18, height: 18))
        XCTAssertEqual(image.accessibilityDescription, "LLM Quota Checker")
    }

    private func entry(_ index: Int, _ provider: ProviderID, visible: Bool = true) -> Slot {
        var connection = Connection(folderPath: "/mock/slot\(index)", provider: provider)
        connection.isVisible = visible
        connection.displayName = "계정 \(index)"
        return Slot(index: index, connection: connection)
    }

    private func account(_ slot: Slot) -> AccountSnapshot {
        var state = AccountSnapshot(id: "C\(slot.index)", email: "private@example.com",
                                    status: .normal, provider: slot.connection!.provider)
        state.connectionID = slot.connection!.id
        return state
    }

    private func session(_ id: String = "first", _ status: SessionActivityStatus = .working,
                         active: Bool = true, operation: String? = nil) -> SessionActivityMainSession {
        .init(threadID: id, source: .cli, taskName: "Private task title", status: status, agents: [],
              isActive: active, planStep: "Private step", activeOperation: operation)
    }

    private func snapshot(_ sessions: [SessionActivityMainSession]) -> SessionActivitySnapshot {
        .init(accountID: "C1", state: .available, source: .cli, sessionID: sessions.first?.id,
              status: sessions.first?.status ?? .inactive, agents: [], sessions: sessions)
    }

    func testMenuPreservesFirstAppearanceOrderAndGroupsAccountsWithoutExposingContent() throws {
        let slots = [entry(3, .antigravity), entry(4, .codex), entry(2, .claude), entry(1, .codex)]
        let states = slots.map(account)
        let state = ServiceMenuState(slots: slots.sorted { $0.index < $1.index }, displayOrder: ["C3", "C4", "C2", "C1"],
                                     states: states, snapshots: [
            "C1": snapshot([session(operation: "File change")])
        ], pingEnabled: { $0 == .codex })
        XCTAssertEqual(state.sections.map(\.id), [.antigravity, .codex, .claude])
        XCTAssertEqual(state.sections.map(\.pingText), ["끔", "켬", "미지원"])
        XCTAssertFalse(state.canAdd)
        XCTAssertTrue(state.hasAccounts)
        let entries = state.sections[1].accounts
        XCTAssertEqual(entries.map(\.displayName), ["계정 4", "계정 1"])
        XCTAssertTrue(entries.allSatisfy(\.verified))
        XCTAssertNil(entries[0].activity)
        XCTAssertEqual(entries[1].activity, "현재 파일 수정 작업 진행 중")
        XCTAssertFalse(String(describing: state).contains("private@example.com"))
        XCTAssertFalse(String(describing: state).contains("Private"))
        let hidden = ServiceMenuState(slots: [entry(3, .antigravity, visible: false)] + slots.dropFirst(),
                                      states: states, snapshots: [:], pingEnabled: { _ in false })
        XCTAssertEqual(hidden.sections.map(\.id), [.codex, .claude])
        XCTAssertFalse(hidden.canAdd)
    }

    func testOnlyVerifiedWorkingSessionsHaveActivityAndUnknownOperationsStayGeneric() {
        let slot = entry(1, .codex)
        let current = account(slot)
        func activity(_ sessions: [SessionActivityMainSession], state: AccountSnapshot? = nil,
                      unavailable: Bool = false) -> String? {
            let value = unavailable ? SessionActivitySnapshot.unavailable(accountID: "C1") : snapshot(sessions)
            return ServiceMenuState(slots: [slot], states: [state ?? current], snapshots: ["C1": value],
                                    pingEnabled: { _ in false }).sections[0].accounts[0].activity
        }
        for status in [SessionActivityStatus.waiting, .inactive, .completed, .stopped, .error, .unknown] {
            XCTAssertNil(activity([session("done", status)]))
        }
        XCTAssertNil(activity([session(active: false)]))
        XCTAssertNil(activity([session()], unavailable: true))
        XCTAssertNil(activity([session()], state: account(entry(1, .codex))))
        XCTAssertNil(activity([session()], state: account(entry(1, .claude))))
        var unknown = current
        unknown.status = .loading
        XCTAssertNil(activity([session()], state: unknown))
        XCTAssertEqual(activity([session(operation: "untrusted --command")]), "현재 작업 진행 중")
        XCTAssertEqual(activity([session("first", .waiting), session("second", operation: "Review")]), "현재 검토 작업 진행 중")
        XCTAssertEqual(activity([session(), session("second")]), "현재 작업 2개 진행 중")
    }

    func testNoConnectionsHiddenAndPendingRequireDifferentActions() {
        func state(_ slots: [Slot]) -> ServiceMenuState {
            ServiceMenuState(slots: slots, states: [], snapshots: [:], pingEnabled: { _ in false })
        }
        let empty = state([Slot(index: 1)])
        XCTAssertFalse(empty.hasAccounts)
        XCTAssertTrue(empty.canAdd)
        let hidden = state([entry(1, .claude, visible: false)])
        XCTAssertTrue(hidden.hasAccounts)
        XCTAssertTrue(hidden.sections.isEmpty)
        XCTAssertFalse(hidden.needsConfirmation)
        let pending = state([Slot(index: 2, pendingPath: "/mock/old")])
        XCTAssertTrue(pending.hasAccounts)
        XCTAssertTrue(pending.needsConfirmation)
        XCTAssertTrue(pending.sections.isEmpty)
        let mixed = state([entry(1, .codex), Slot(index: 2, pendingPath: "/mock/old")])
        XCTAssertTrue(mixed.needsConfirmation)
        XCTAssertEqual(mixed.sections.map(\.id), [.codex])
        let message = EmptyAccountsPresentation(hasRegisteredAccounts: true, needsConfirmation: true)
        XCTAssertTrue(message.detail.contains("서비스 확인"))
        XCTAssertFalse(message.message.contains("숨겨"))
    }
}
