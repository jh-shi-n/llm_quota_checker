import Foundation
import SwiftUI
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
        var state = AccountSnapshot(id: "C\(slot.index)", email: "user\(slot.index)@example.com",
                                    status: .normal, provider: slot.connection!.provider)
        state.connectionID = slot.connection!.id
        return state
    }

    private func session(_ id: String = "first", _ status: SessionActivityStatus = .working,
                         active: Bool = true, operation: String? = nil) -> SessionActivityMainSession {
        .init(threadID: id, source: .cli, taskName: "Private task title", status: status, agents: [],
              isActive: active, planStep: "Private step", activeOperation: operation, lastActivityAt: Date())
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
        XCTAssertEqual(state.sections.map(\.pingText), ["Off", "On", "Off"])
        XCTAssertEqual(state.sections.flatMap(\.accounts).map(\.email),
                       ["user3@example.com", "user4@example.com", "user1@example.com", "user2@example.com"])
        XCTAssertFalse(state.canAdd)
        XCTAssertTrue(state.hasAccounts)
        let entries = state.sections[1].accounts
        XCTAssertEqual(entries.map(\.displayName), ["계정 4", "계정 1"])
        XCTAssertTrue(entries.allSatisfy(\.verified))
        XCTAssertNil(entries[0].activity)
        XCTAssertEqual(entries[1].activity, "현재 파일 수정 작업 진행 중")
        XCTAssertFalse(String(describing: state).contains("/mock/"))
        XCTAssertFalse(String(describing: state).contains("Private"))
        let hidden = ServiceMenuState(slots: [entry(3, .antigravity, visible: false)] + slots.dropFirst(),
                                      states: states, snapshots: [:], pingEnabled: { _ in false })
        XCTAssertEqual(hidden.sections.map(\.id), [.codex, .claude])
        XCTAssertFalse(hidden.sections.flatMap(\.accounts).contains { $0.email == "user3@example.com" })
        XCTAssertFalse(hidden.canAdd)
    }

    func testMenuOnlyShowsEmailForTheCurrentVerifiedLogin() {
        let slot = entry(1, .codex)
        func menu(_ state: AccountSnapshot?) -> ServiceMenuState {
            ServiceMenuState(slots: [slot], states: [state].compactMap { $0 }, snapshots: [:],
                             pingEnabled: { _ in false })
        }
        let original = menu(account(slot))
        var updated = account(slot)
        updated.email = "  New+work@example.com\n"
        XCTAssertNotEqual(menu(updated), original)
        XCTAssertEqual(menu(updated).sections[0].accounts[0].email, "New+work@example.com")
        for missing: String? in [nil, "", "  \n"] {
            updated.email = missing
            let row = menu(updated).sections[0].accounts[0]
            XCTAssertTrue(row.verified)
            XCTAssertNil(row.email)
            XCTAssertEqual(row.displayName, "계정 1")
        }
        var differentProvider = account(slot)
        differentProvider.provider = .claude
        var differentSlot = account(slot)
        differentSlot.id = "C2"
        var invalid: [AccountSnapshot?] = [nil, account(entry(1, .codex)), differentSlot, differentProvider]
        for status: AccountStatus in [.loading, .offline, .loginRequired, .notConfigured, .codexNotFound, .timeout, .error] {
            var state = account(slot)
            state.status = status
            invalid.append(state)
        }
        for state in invalid {
            let row = menu(state).sections[0].accounts[0]
            XCTAssertFalse(row.verified)
            XCTAssertNil(row.email)
            XCTAssertEqual(row.displayName, "계정 1")
        }
    }

    func testMenuReadsPingOncePerServiceIncludingClaude() {
        let slots = [entry(1, .claude), entry(2, .codex), entry(3, .codex), entry(4, .antigravity)]
        for enabled in [true, false] {
            var requested = [ProviderID]()
            let state = ServiceMenuState(slots: slots, states: slots.map(account), snapshots: [:]) { provider in
                requested.append(provider)
                return enabled
            }
            XCTAssertEqual(requested, [.claude, .codex, .antigravity])
            let label = enabled ? "On" : "Off"
            XCTAssertEqual(state.sections.map(\.pingText), [label, label, label])
        }
    }

    @MainActor
    func testMenuWrapsLongLoginsAndAlignsPingAcrossServices() {
        func size(_ provider: ProviderID, email: String?) -> CGSize {
            let slot = entry(1, provider)
            var state = account(slot)
            state.email = email
            let menu = ServiceMenuState(slots: [slot], states: [state], snapshots: [:], pingEnabled: { _ in false })
            let view = ConnectedServicesView(sections: menu.sections, canAdd: true, onConnect: {}, onSettings: {})
            return NSHostingController(rootView: AnyView(view)).view.fittingSize
        }
        let short = size(.claude, email: "demo@example.com")
        let supported = size(.codex, email: "demo@example.com")
        let long = size(.claude, email: String(repeating: "m", count: 63) + "@example.com")
        XCTAssertEqual(short.width, 340, accuracy: 1)
        XCTAssertLessThan(short.height, 200)
        XCTAssertEqual(long.width, short.width, accuracy: 1)
        XCTAssertGreaterThan(long.height, short.height + 10)
        XCTAssertEqual(supported.height, short.height, accuracy: 1)
    }

    @MainActor
    func testMenuKeepsActionsReachableWithFourLongEmails() {
        let slots = [entry(1, .claude), entry(2, .codex), entry(3, .antigravity), entry(4, .codex)]
        let address = String(repeating: "m", count: 63) + "@"
            + String(repeating: String(repeating: "m", count: 60) + ".", count: 3) + "org"
        let states = slots.map { slot in
            var state = account(slot)
            state.email = address
            return state
        }
        let menu = ServiceMenuState(slots: slots, states: states, snapshots: [:], pingEnabled: { _ in true })
        XCTAssertEqual(menu.sections.flatMap(\.accounts).compactMap(\.email), Array(repeating: address, count: 4))
        let view = ConnectedServicesView(sections: menu.sections, canAdd: menu.canAdd, onConnect: {}, onSettings: {})
        let size = NSHostingController(rootView: AnyView(view)).view.fittingSize
        XCTAssertEqual(size.width, 340, accuracy: 1)
        XCTAssertLessThanOrEqual(size.height, 520)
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

    func testCachedWorkingRootsExpireAtTheSameInstantForEveryProvider() {
        let start = Date(timeIntervalSince1970: 2_000_000)
        let old = SessionActivityMainSession(threadID: "old", source: .cli, taskName: "Private", status: .working,
            agents: [.init(threadID: "child", parentThreadID: "old", label: "Agent", status: .working)],
            lastActivityAt: start)
        let other = SessionActivityMainSession(threadID: "new", source: .cli, taskName: "New", status: .working,
            agents: [], lastActivityAt: start.addingTimeInterval(1))
        for provider in [ProviderID.codex, .claude, .antigravity] {
            let slot = entry(1, provider)
            func activity(_ elapsed: Double, _ roots: [SessionActivityMainSession]) -> String? {
                ServiceMenuState(slots: [slot], states: [account(slot)], snapshots: ["C1": snapshot(roots)],
                                 now: start.addingTimeInterval(elapsed), pingEnabled: { _ in false })
                    .sections.first?.accounts.first?.activity
            }
            XCTAssertEqual(activity(899, [old, other]), "현재 작업 2개 진행 중")
            XCTAssertEqual(activity(900, [old, other]), "현재 작업 진행 중")
            XCTAssertNil(activity(900, [old]))
            XCTAssertNil(activity(901, [old, other]))
        }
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
