import AppKit

/// AX API는 주 화면 좌상단 원점(y 아래 방향)의 CG 좌표를, AppKit은 좌하단 원점을 쓴다.
/// 두 공간은 x가 같고 y만 주 화면 높이 기준으로 뒤집힌다 — 변환식은 양방향이 동일하다.
enum ScreenCoords {
    private static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.maxY ?? 0
    }

    static func nsToCG(_ rect: NSRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryScreenHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func cgToNS(_ rect: CGRect) -> NSRect {
        NSRect(x: rect.minX, y: primaryScreenHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}

extension NSRect {
    /// 다른 사각형과 겹치는 넓이 (안 겹치면 0)
    func overlapArea(with other: NSRect) -> CGFloat {
        let rect = intersection(other)
        return rect.isNull || rect.isEmpty ? 0 : rect.width * rect.height
    }
}

extension NSScreen {
    /// 이 화면의 디스플레이 ID
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    static func withDisplayID(_ id: CGDirectDisplayID) -> NSScreen? {
        screens.first { $0.displayID == id }
    }

    /// 마우스 포인터가 있는 화면 (못 찾으면 주 화면)
    static var underMouse: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? main
    }

    /// CG 좌표 사각형(창 프레임 등)과 가장 많이 겹치는 화면
    static func largestOverlap(withCG rect: CGRect) -> NSScreen? {
        let nsRect = ScreenCoords.cgToNS(rect)
        return screens.max { $0.frame.overlapArea(with: nsRect) < $1.frame.overlapArea(with: nsRect) }
    }
}
