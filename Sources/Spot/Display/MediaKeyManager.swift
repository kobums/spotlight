import AppKit
import CoreGraphics

/// 키보드의 밝기·볼륨 미디어 키를 가로채 포커스된 화면·소리 나는 모니터로 돌린다 (MonitorControl 대체).
///
/// macOS는 내장 디스플레이가 없거나 외장 모니터가 애플 지원 모델이 아니면 밝기 키를
/// 무시하고, DisplayPort/HDMI로 나가는 오디오는 볼륨 키를 아예 받지 않는다.
/// 이 이벤트 탭이 그 키를 잡아 DisplayControlManager(DDC 또는 감마)로 넘긴다.
///
/// 우리가 처리한 키만 삼키고, 제어 대상이 없으면 이벤트를 그대로 흘려보내
/// 내장 디스플레이·일반 오디오 장치의 기본 동작을 해치지 않는다.
final class MediaKeyManager {
    static let shared = MediaKeyManager()

    // NX 시스템 정의 이벤트의 미디어 키 종류 (IOKit ev_keymap.h)
    private enum MediaKey: Int32 {
        case soundUp = 0
        case soundDown = 1
        case brightnessUp = 2
        case brightnessDown = 3
        case mute = 7

        var label: String {
            switch self {
            case .soundUp: return "볼륨 올리기"
            case .soundDown: return "볼륨 내리기"
            case .brightnessUp: return "밝기 올리기"
            case .brightnessDown: return "밝기 내리기"
            case .mute: return "음소거"
            }
        }
    }

    /// 미디어 키가 실려 오는 이벤트 종류. CGEventType에는 이 값(14)에 해당하는
    /// 케이스가 없어 CGEventType(rawValue:)로는 만들 수 없다 — raw 값으로만 비교한다.
    private static let systemDefinedRawType = NSEvent.EventType.systemDefined.rawValue
    /// systemDefined 이벤트 중 미디어 키를 나르는 서브타입 (NX_SUBTYPE_AUX_CONTROL_BUTTONS)
    private static let auxControlSubtype: Int16 = 8

    /// 기본 조절 폭. macOS 밝기 눈금이 16단계라 100/16 ≈ 6.
    private static let coarseStep = 6
    /// ⇧⌥ 동시 입력 시 미세 조절 (macOS의 1/4 눈금 관례)
    private static let fineStep = 2
    /// 포커스 창 조회 제한 시간(초)
    private static let axTimeout: Float = 0.2
    /// 이 간격(초) 안에 이어지는 밝기 키는 직전 대상 화면을 그대로 쓴다
    private static let targetReuseInterval: TimeInterval = 0.5
    private var lastBrightnessTarget: (display: CGDirectDisplayID?, at: Date)?

    private let enabledKey = "mediaKeysEnabled"
    private let promptedKey = "mediaKeysPermissionPrompted"
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var permissionPoll: Timer?

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey, default: true)
    }

    /// 탭이 실제로 살아 있는지 (권한 없으면 false)
    var isRunning: Bool { tap != nil }

    /// 마지막으로 받은 밝기·볼륨 키와 시각 — `밝기 진단`에서 "키가 아예 안 오는가"와
    /// "왔는데 모니터가 안 바뀌는가"를 가르는 근거
    private(set) var lastKey: (name: String, at: Date)?

    // MARK: - 수명 주기

    func start() {
        guard isEnabled, tap == nil else { return }
        // 이벤트 탭은 손쉬운 사용 권한이 필요하다. 기본 활성 기능이므로 최초 1회는
        // 시스템 프롬프트를 띄우고, 사용자가 설정에서 권한을 주면 재시작 없이
        // 붙도록 잠시 감시한다. (초기 구현은 조용히 포기해 새로 설치한 머신에서
        // 미디어 키가 이유 표시 없이 전부 무반응이었다.)
        guard AXIsProcessTrusted() else {
            if !UserDefaults.standard.bool(forKey: promptedKey) {
                UserDefaults.standard.set(true, forKey: promptedKey)
                AccessibilityPermission.ensureTrusted()
            }
            SpotLog.error("미디어 키 비활성 — 손쉬운 사용 권한 없음", .mediaKeys)
            watchPermission()
            return
        }

        let mask = CGEventMask(1 << Self.systemDefinedRawType)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let manager = Unmanaged<MediaKeyManager>.fromOpaque(userInfo).takeUnretainedValue()
                return manager.handle(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            SpotLog.error("미디어 키 이벤트 탭 생성 실패", .mediaKeys)
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.runLoopSource = source
        SpotLog.info("미디어 키 이벤트 탭 시작", .mediaKeys)
    }

    func stop() {
        permissionPoll?.invalidate()
        permissionPoll = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        runLoopSource = nil
        tap = nil
    }

    /// 권한 부여를 감시하다 트러스트되면 즉시 탭을 붙인다 (5분 후 포기 —
    /// 이후에도 메뉴를 열면 start()가 다시 시도한다)
    private func watchPermission() {
        guard permissionPoll == nil else { return }
        var remaining = 100
        permissionPoll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            remaining -= 1
            if AXIsProcessTrusted() {
                timer.invalidate()
                self.permissionPoll = nil
                self.start()
            } else if remaining <= 0 {
                timer.invalidate()
                self.permissionPoll = nil
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: enabledKey)
        if enabled {
            AccessibilityPermission.ensureTrusted()
            start()
        } else {
            stop()
        }
    }

    // MARK: - 이벤트 처리

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // 타임아웃이나 사용자 입력으로 탭이 꺼지면 되살린다
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            SpotLog.info("미디어 키 탭이 시스템에 의해 꺼짐 (\(type == .tapDisabledByTimeout ? "타임아웃" : "사용자 입력")) — 재활성화", .mediaKeys)
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == Self.systemDefinedRawType,
              let nsEvent = NSEvent(cgEvent: event),
              nsEvent.subtype.rawValue == Self.auxControlSubtype
        else { return Unmanaged.passUnretained(event) }

        let data = nsEvent.data1
        let keyCode = Int32((data & 0xFFFF_0000) >> 16)
        let flags = data & 0x0000_FFFF
        let isKeyDown = ((flags & 0xFF00) >> 8) == 0x0A
        guard isKeyDown, let key = MediaKey(rawValue: keyCode) else {
            return Unmanaged.passUnretained(event)
        }

        // 런루프 소스를 메인에 달았으므로 이 콜백은 메인 스레드에서 불린다 —
        // 캐시(메인 전용)를 그대로 읽고, 삼킬지 여부를 동기로 결정한다.
        // DDC 쓰기는 DisplayControlManager가 큐로 넘긴다. 포커스 창 조회와 내장 화면 밝기는
        // 여기서 동기로 돌므로, 조회에 제한 시간을 두고 연속 입력에서는 건너뛴다.
        let handled = Thread.isMainThread
            ? perform(key, modifiers: nsEvent.modifierFlags)
            : DispatchQueue.main.sync { self.perform(key, modifiers: nsEvent.modifierFlags) }
        return handled ? nil : Unmanaged.passUnretained(event)
    }

    /// 실제 제어 수행. 제어 대상이 없으면 false를 돌려 이벤트를 시스템에 넘긴다.
    ///
    /// 대상 선정이 키마다 다르다: 밝기는 **포커스된 창이 있는 화면**(내장 포함),
    /// 볼륨·음소거는 **기본 오디오 출력 장치와 이름이 일치하는 모니터**(소리는
    /// 포커스와 무관하게 한 곳으로 나간다).
    private func perform(_ key: MediaKey, modifiers: NSEvent.ModifierFlags) -> Bool {
        let manager = DisplayControlManager.shared
        lastKey = (key.label, Date())
        let fine = modifiers.contains(.shift) && modifiers.contains(.option)
        let step = fine ? Self.fineStep : Self.coarseStep

        let feedback: DisplayControlManager.Feedback?
        switch key {
        case .brightnessUp:   feedback = manager.adjustBrightness(by: step, displayID: brightnessTarget())
        case .brightnessDown: feedback = manager.adjustBrightness(by: -step, displayID: brightnessTarget())
        case .soundUp:        feedback = manager.adjustVolume(by: step)
        case .soundDown:      feedback = manager.adjustVolume(by: -step)
        case .mute:           feedback = manager.toggleMute()
        }

        // HUD는 DisplayControlManager가 직접 띄운다 (런처 명령과 공용)
        return feedback != nil
    }

    /// 밝기 키의 대상 화면. 키를 누르고 있는 동안에는 포커스 창을 다시 조회하지 않는다 —
    /// 앞에 있는 앱이 응답하지 않으면 조회마다 axTimeout만큼 메인 스레드가 멈추기 때문이다.
    private func brightnessTarget() -> CGDirectDisplayID? {
        let display: CGDirectDisplayID?
        if let last = lastBrightnessTarget, Date().timeIntervalSince(last.at) < Self.targetReuseInterval {
            display = last.display
        } else {
            display = Self.focusedDisplay()
        }
        lastBrightnessTarget = (display, Date())
        return display
    }

    /// 포커스된 창이 있는 디스플레이. 마우스 커서 위치는 보지 않는다.
    /// 포커스 창이 없으면(바탕화면 클릭 등) 시스템이 활성으로 보는 화면(NSScreen.main).
    private static func focusedDisplay() -> CGDirectDisplayID? {
        (focusedWindowScreen() ?? NSScreen.main)?.displayID
    }

    private static func focusedWindowScreen() -> NSScreen? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        // 이벤트 탭 콜백 안이라 응답 없는 앱을 기본 제한(6초)까지 기다리면 입력이 막힌다
        AXUIElementSetMessagingTimeout(element, axTimeout)
        guard let window = AX.element(AX.attribute(element, kAXFocusedWindowAttribute as String)) else { return nil }
        AXUIElementSetMessagingTimeout(window, axTimeout)
        // Finder의 바탕화면은 창이 아니면서 여러 화면에 걸친다 — 진짜 창만 인정한다
        guard AX.attribute(window, kAXRoleAttribute as String) as? String == kAXWindowRole as String,
              let frame = AX.frame(of: window) else { return nil }
        return NSScreen.largestOverlap(withCG: frame)
    }
}
