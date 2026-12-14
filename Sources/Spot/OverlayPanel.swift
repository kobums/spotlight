import AppKit

/// 화면 위에 뜨는 투명 오버레이 패널 (힌트·그리드·모드 HUD·모니터 HUD·입력 소스 배지 공통).
/// 최상단(.screenSaver) 레벨에 클릭은 통과하고, 활성화하지 않는 패널이라 다른 앱의 포커스를 뺏지 않는다.
class OverlayPanel: NSPanel {
    convenience init(frame: NSRect,
                     collectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]) {
        self.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        self.collectionBehavior = collectionBehavior
    }
}

/// 잠깐 떴다 사라지는 표시용 오버레이(모니터 HUD·입력 소스 배지).
/// 키 윈도우가 되지 않는다. 떠 있는 동안 다시 부르면 내용·위치를 바꾸고 사라지는 시각을 뒤로 미룬다.
final class TransientOverlay {
    private let collectionBehavior: NSWindow.CollectionBehavior
    private var panel: OverlayPanel?
    private var hideWork: DispatchWorkItem?

    init(collectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]) {
        self.collectionBehavior = collectionBehavior
    }

    func show(_ view: NSView, frame: NSRect, duration: TimeInterval) {
        let panel = self.panel ?? OverlayPanel(frame: frame, collectionBehavior: collectionBehavior)
        panel.contentView = view
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}
