import AppKit
import SwiftUI

/// 키를 삼키는 모드 오버레이(힌트·그리드·스크롤 HUD·창 HUD) 공통 기반.
///
/// nonactivating 패널을 키 윈도우로 띄워 키 입력만 받고 클릭은 통과시킨다.
/// 키 포커스를 잃으면(다른 곳 클릭) 자동 취소. 서브클래스는 present(frame:view:)로
/// 띄우고 handle(_:)로 키를 처리한다.
class ModeOverlayController: NSObject, NSWindowDelegate {
    private final class KeyPanel: OverlayPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    private(set) var panel: NSPanel?
    private var keyMonitor: Any?

    var isVisible: Bool { panel?.isVisible ?? false }

    /// 패널 생성·표시 + 키 모니터 설치 (이미 떠 있으면 먼저 취소)
    func present(frame: NSRect, view: NSView) {
        cancel()

        let panel = KeyPanel(frame: frame)
        panel.delegate = self
        panel.contentView = view
        panel.setFrame(frame, display: true)
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event)
        }
    }

    func cancel() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
        didCancel()
    }

    /// 서브클래스 훅 — cancel 시 추가 정리 (콜백 해제 등)
    func didCancel() {}

    /// 서브클래스가 키를 처리한다. nil 반환 = 이벤트 삼킴 (기본).
    func handle(_ event: NSEvent) -> NSEvent? { nil }

    func windowDidResignKey(_ notification: Notification) {
        cancel()
    }

    /// 대상 창이 걸친 화면(없으면 주 화면) 하단 가운데에 한 줄 안내 HUD를 띄운다 (스크롤·창 모드)
    func presentHUD(_ text: LocalizedStringKey, width: CGFloat, nearWindow windowFrame: CGRect?) {
        let screen = windowFrame.flatMap { frame in
            let nsRect = ScreenCoords.cgToNS(frame)
            return NSScreen.screens.first { $0.frame.intersects(nsRect) }
        } ?? NSScreen.main
        guard let screen else { return }

        let size = NSSize(width: width, height: 44)
        let origin = NSPoint(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.minY + 60
        )
        present(frame: NSRect(origin: origin, size: size),
                view: NSHostingView(rootView: ModeHUDView(text: text)))
    }
}

/// 스크롤·창 모드 하단의 키 안내 캡슐
private struct ModeHUDView: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Capsule().fill(Color.black.opacity(0.78)))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension Color {
    /// 힌트 라벨·그리드 칸 라벨·한글 입력 배지의 노란색
    static let hintYellow = Color(red: 1.0, green: 0.87, blue: 0.4)
}
