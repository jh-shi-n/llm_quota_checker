import QuotaCore
import QuotaFeatures
// 목적: 최초 연결 화면의 실제 AppKit 호스트 구성과 크기 보장
// 이용처: 앱 시작 연결 창 및 창 레이아웃 통합 검증
// 사용방법: make 호출 후 앱 호스트에서 delegate·표시 수명 관리
import AppKit
import SwiftUI

/// 앱과 테스트가 공유하는 계정 연결 창 생성 경계
@MainActor
public enum AccountSetupWindow {
    /// 화면 연결 이후 콘텐츠 크기와 최소 크기를 적용한 연결 창 반환
    public static func make(
        guide: AccountConnectionGuide,
        onClose: @escaping () -> Void
    ) -> NSWindow {
        let window = GuideWindow(
            contentRect: NSRect(origin: .zero, size: AccountSetupView.windowSize),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.title = "LLM Quota Checker 계정 연결"
        window.isReleasedWhenClosed = false
        window.onEscape = { [weak guide] in
            guard let guide, guide.page == .complete else { return false }
            guide.close()
            onClose()
            return true
        }
        window.contentViewController = NSHostingController(rootView: AccountSetupView(
            guide: guide, onClose: onClose
        ))
        window.contentMinSize = AccountSetupView.windowSize
        window.setContentSize(AccountSetupView.windowSize)
        return window
    }
}

/// The completion screen has a default action but no visible cancel button.
@MainActor
private final class GuideWindow: NSWindow {
    var onEscape: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           onEscape?() == true {
            onEscape = nil
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
