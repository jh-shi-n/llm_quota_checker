@testable import QuotaCore
@testable import QuotaInfrastructure
@testable import QuotaFeatures
@testable import QuotaUI
// 목적: 설정 통합의 기존 저장 호환성과 편집 초안 보존 검증
// 이용처: 표시 방식·계정 목록·외부 설정 변경의 회귀 검사
// 사용방법: swift test --filter SettingsConsolidationTests
// 실행 예시: 잔디·막대·선 왕복 및 외부 계정 연결과 입력 초안의 동시 변경
import AppKit
import Foundation
import SwiftUI
import XCTest

/// 표시 정책 변경과 계정 편집의 저장 경계 검증
@MainActor
final class SettingsConsolidationTests: XCTestCase {
    func testUpdateRestoresExistingWindowBeforeBringingItForward() throws {
        _ = NSApplication.shared
        let window = TestSettingsWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        for systemScene in [true, false] {
            window.calls = []
            let existing = try XCTUnwrap(SettingsWindowPresentation.existing(
                system: systemScene ? window : nil, fallback: systemScene ? nil : window))
            XCTAssertTrue(existing === window)
            SettingsWindowPresentation.show(existing)
            XCTAssertEqual(window.calls, ["restore", "front"])
        }
        XCTAssertNil(SettingsWindowPresentation.existing(system: nil, fallback: nil))
    }

    func testUpdateNavigationReusesStateAndOnlyResetsGeneralScroll() {
        let navigation = SettingsNavigation()
        for (index, tab) in SettingsTab.allCases.enumerated() {
            navigation.selectedTab = tab
            navigation.showUpdates()
            XCTAssertEqual(navigation.selectedTab, .general)
            XCTAssertEqual(navigation.updateRequest, index + 1)
        }
    }

    /// 탭 제목·순서와 전용 SVG 이름의 고정 계약 검증
    func testSettingsTabsKeepApprovedOrderAndTitles() {
        XCTAssertEqual(SettingsTab.allCases, [.general, .accounts, .quota, .display, .notifications])
        XCTAssertEqual(SettingsTab.allCases.map(\.title), ["일반", "계정", "할당량", "표시", "알림"])
        XCTAssertEqual(SettingsTab.allCases.map(\.resourceName), [
            "settings-tab-general", "settings-tab-accounts", "settings-tab-quota", "settings-tab-display", "settings-tab-notifications"
        ])
        for tab in SettingsTab.allCases {
            XCTAssertEqual(SettingsTab.loadIcon(named: tab.resourceName)?.isTemplate, true)
        }
        XCTAssertNil(SettingsTab.loadIcon(named: "missing-settings-tab"))
    }

    /// 실제 탭 선택 버튼에 네 아이콘과 상단 이미지 배치 적용 검증
    func testSettingsTabSelectorRendersImagesOnRadioButtons() throws {
        let host = NSHostingView(rootView: SettingsTabSelector(selection: .constant(.general)))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 76)
        host.layoutSubtreeIfNeeded()

        let buttons = descendants(of: host).compactMap { $0 as? NSButton }
        for tab in SettingsTab.allCases {
            let button = try XCTUnwrap(buttons.first {
                $0.identifier?.rawValue == "settings-tab-\(tab.rawValue)"
            }, tab.title)
            XCTAssertEqual(button.title, tab.title)
            XCTAssertEqual(button.imagePosition, .imageAbove)
            XCTAssertTrue(try XCTUnwrap(button.image, tab.title).isValid)
            XCTAssertEqual(button.accessibilityRole(), .radioButton)
            XCTAssertEqual(button.accessibilityTitle(), tab.title)
            XCTAssertEqual((button.accessibilityValue() as? NSNumber)?.intValue, tab == .general ? 1 : 0)
        }
    }

    /// 호스팅된 탭 선택기의 네이티브 하위 뷰 탐색
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    /// 임시 설치 번들의 SVG 로드 및 패키지 번들 대체 경로 미호출 검증
    func testSettingsTabIconLoadsInstalledBundleWithoutFallback() throws {
        let resources = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = resources.appendingPathComponent("CodexQuotaMonitor_QuotaUI.bundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: resources) }
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24">
          <rect width="24" height="24" fill="black"/>
        </svg>
        """
        try svg.write(to: bundle.appendingPathComponent("settings-tab-general.svg"), atomically: true, encoding: .utf8)

        let image = SettingsTab.loadIcon(named: "settings-tab-general", resourcesURL: resources) {
            XCTFail("설치 번들이 있으면 패키지 번들 조회 금지")
            return Bundle.main
        }

        let loaded = try XCTUnwrap(image)
        XCTAssertTrue(loaded.isValid)
        XCTAssertTrue(loaded.isTemplate)
        XCTAssertEqual(loaded.size.width, 24)
        XCTAssertEqual(loaded.size.height, 24)
    }

    /// 설정 표기 변환 후에도 내부 ID와 공용 기본 이름 유지 검증
    func testSettingsSlotLabelsDoNotChangeInternalIDs() {
        let ids = PreferencesStore.stableAccountIDs
        XCTAssertEqual(ids.map(SettingsAccountLabel.slot), ["슬롯1", "슬롯2", "슬롯3", "슬롯4"])
        XCTAssertEqual(ids, ["C1", "C2", "C3", "C4"])
        XCTAssertEqual(AccountDisplayName.resolved("", slotID: "C1"), "C1")
        XCTAssertEqual(SettingsAccountLabel.slot("other"), "other")
    }

    /// 빈 경로와 제공자별 메타데이터의 배지 매핑 검증
    func testSettingsProviderBadgesUseExistingDetection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: "  "), "비어 있음")
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: root.path), "미확인")
        try Data().write(to: root.appendingPathComponent(".credentials.json"))
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: root.path), "Claude")
        try Data().write(to: root.appendingPathComponent("auth.json"))
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: root.path), "선택 필요")
        let confirmed = Slot(index: 1, connection: Connection(folderPath: root.path, provider: .claude))
        let pending = Slot(index: 2, pendingPath: root.path)
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: root.path, stored: confirmed), "Claude")
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: root.path, stored: pending), "확인 필요")
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: root.appendingPathComponent("new").path, stored: confirmed), "미확인")
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: "partial"), "미확인")
        try FileManager.default.removeItem(at: root.appendingPathComponent(".credentials.json"))
        XCTAssertEqual(SettingsAccountLabel.providerBadge(path: root.path), "Codex")
    }

    /// 세 제공자와 독립·비공식 관계를 포함한 앱 정보 검증
    func testSettingsFooterCoversAllThreeProviders() {
        XCTAssertEqual(SettingsView.footerText, "OpenAI, Anthropic 및 Google과 제휴 관계가 없는 비공식 독립 프로젝트입니다.")
    }

    /// 이전 옵션 복원과 표시 방식 변경에서 형태·날짜 범위 유지 검증
    func testDisplayModeKeepsLegacyEncodingAndPreservesChartStyle() throws {
        for (enabled, style, expected) in [
            (false, TokenChartStyle.line, TokenUsageDisplayMode.heatmap),
            (true, .bar, .weeklyBar), (true, .line, .weeklyLine)
        ] {
            var options = TokenUsageOptions(weeklyChartEnabled: enabled, chartStyle: style, retentionMonths: 6)
            XCTAssertEqual(options.displayMode, expected)
            options.displayMode = .weeklyLine
            options.displayMode = .heatmap
            XCTAssertFalse(options.weeklyChartEnabled)
            XCTAssertEqual(options.chartStyle, .line)
            options.displayMode = .weeklyBar
            XCTAssertEqual(options.chartStyle, .bar)
            XCTAssertEqual(options.retentionMonths, 6)
            let restored = try JSONDecoder().decode(TokenUsageOptions.self, from: JSONEncoder().encode(options))
            XCTAssertEqual(restored.displayMode, .weeklyBar)
            XCTAssertEqual(restored, options)
        }
    }

    /// 외부 이름 변경에서 수정 중인 슬롯 보존 및 미편집 슬롯 동기화 검증
    func testExternalNamesUpdateOnlyUntouchedDrafts() {
        let merged = SettingsView.mergingNameDrafts(
            ["C1": "입력 중 ", "C2": "기존 이름"],
            previous: ["C1": "원래 이름", "C2": "기존 이름"],
            current: ["C1": "외부 변경", "C2": "새 이름", "C3": "추가 계정"]
        )
        XCTAssertEqual(merged, ["C1": "입력 중 ", "C2": "새 이름", "C3": "추가 계정"])
        XCTAssertEqual(SettingsView.mergingNameDrafts(["C1": ""], previous: [:], current: ["C1": "연결 계정"]), ["C1": "연결 계정"])
    }

    /// 경로 편집 중 외부 계정 추가에서 미저장 경로와 저장 기준 유지 검증
    func testExternalPathChangesPreserveEditedSlotsAndUpdateValidationBaseline() {
        var draft = SettingsView.AccountPathsDraft(paths: ["/old", "", "", ""])
        draft.replace(at: 0, text: "/editing")
        draft.synchronize(paths: ["/external", "/connected", "", ""])
        XCTAssertEqual(draft.paths, ["/editing", "/connected", "", ""])
        draft.replace(at: 0, text: "/external")
        draft.synchronize(paths: ["/new", "/connected", "", ""])
        XCTAssertEqual(draft.paths, ["/new", "/connected", "", ""])
    }

    func testChangedAccountPathNeedsExplicitResolutionBeforeCommitOrCleanup() throws {
        var draft = SettingsView.AccountPathsDraft(paths: ["/old", "/unchanged"])
        XCTAssertTrue(draft.canClean(at: 0, saved: "/old"))
        XCTAssertFalse(draft.canClean(at: 0, saved: "/new"))
        draft.replace(at: 0, text: "")
        XCTAssertFalse(draft.canClean(at: 0, saved: "/old"))
        draft.synchronize(paths: ["/new", "/unchanged", "/added"])
        XCTAssertTrue(draft.edited)
        XCTAssertEqual(draft.conflicts, [0])
        XCTAssertFalse(draft.canClean(at: 0, saved: "/new"))
        XCTAssertTrue(draft.canClean(at: 1, saved: "/unchanged"))
        XCTAssertEqual(draft.paths[2], "/added")
        XCTAssertNil(draft.commit(validator: .live))
        var keep = draft
        keep.resolve(0, keepDraft: true)
        XCTAssertEqual(try XCTUnwrap(keep.commit(validator: .live)), ["", "/unchanged", "/added", ""])
        XCTAssertFalse(keep.canClean(at: 0, saved: "/new"))
        keep.synchronize(paths: ["", "/unchanged", "/added"])
        XCTAssertTrue(keep.conflicts.isEmpty)
        XCTAssertFalse(keep.edited)
        draft.resolve(0, keepDraft: false)
        XCTAssertEqual(draft.paths[0], "/new")
        XCTAssertTrue(draft.canClean(at: 0, saved: "/new"))
        XCTAssertFalse(draft.edited)
        draft.replace(at: 1, text: "/same")
        draft.synchronize(paths: ["/new", "/same", "/added"])
        XCTAssertTrue(draft.conflicts.isEmpty)
        XCTAssertFalse(draft.edited)
    }

    /// 슬롯 순서 변경과 무관한 이름·표시 여부·경로 연결 유지 검증
    func testReorderingDoesNotMoveAccountSettingsBetweenSlots() throws {
        let suite = "SettingsConsolidationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PreferencesStore(userDefaults: defaults)
        store.updateAccountDisplayNames(["C1": "업무", "C3": "개인"])
        store.updateEnabledAccountIDs(["C1", "C3"])
        store.updateAccountDisplayOrder(AccountOrderEditor.moving(store.accountDisplayOrder, slotID: "C3", toInsertionIndex: 0))
        let states = [AccountState(id: "C1", status: .normal), AccountState(id: "C3", status: .normal)]
        XCTAssertEqual(store.visibleAccounts(states).map(\.id), ["C3", "C1"])
        XCTAssertEqual(store.displayName(for: "C1"), "업무")
        XCTAssertEqual(store.displayName(for: "C3"), "개인")
        store.updateEnabledAccountIDs([])
        XCTAssertTrue(store.visibleAccounts(states).isEmpty)
        store.updateEnabledAccountIDs(["C1", "C3"])
        XCTAssertEqual(store.visibleAccounts(states).map(\.id), ["C3", "C1"])
        XCTAssertEqual(PreferencesStore(userDefaults: defaults).accountDisplayNames, store.accountDisplayNames)
    }
}

@MainActor
private final class TestSettingsWindow: NSWindow {
    var calls: [String] = []
    override var isMiniaturized: Bool { true }
    override func deminiaturize(_ sender: Any?) { calls.append("restore") }
    override func makeKeyAndOrderFront(_ sender: Any?) { calls.append("front") }
}
