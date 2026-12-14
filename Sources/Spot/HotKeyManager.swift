import Carbon.HIToolbox

/// 글로벌 핫키 관리. Carbon RegisterEventHotKey는 입력 모니터링 권한이 필요 없다.
final class HotKeyManager {
    enum HotKeyID: UInt32 {
        case launcher = 1 // ⌥Space
        case hints = 2    // ⌃Space

        // 창 배치 — 사용자가 Rectangle에서 쓰던 단축키 그대로
        case windowLeftHalf = 10, windowRightHalf, windowTopHalf, windowBottomHalf
        case windowTopLeft, windowTopRight, windowBottomLeft, windowBottomRight
        case windowMaximize, windowMaximizeHeight, windowCenter, windowRestore
        case windowSmaller, windowLarger, windowNextDisplay, windowPrevDisplay
    }

    static let shared = HotKeyManager()
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var handlers: [UInt32: () -> Void] = [:]
    private var handlerInstalled = false

    func register(_ id: HotKeyID, keyCode: Int, modifiers: Int, handler: @escaping () -> Void) {
        installEventHandlerIfNeeded()
        handlers[id.rawValue] = handler

        let hotKeyID = EventHotKeyID(signature: OSType(0x53504F54), id: id.rawValue) // 'SPOT'
        var ref: EventHotKeyRef?
        RegisterEventHotKey(
            UInt32(keyCode),
            UInt32(modifiers),
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &ref
        )
        refs[id.rawValue] = ref
    }

    func unregister(_ id: HotKeyID) {
        if let ref = refs[id.rawValue] {
            UnregisterEventHotKey(ref)
        }
        refs[id.rawValue] = nil
        handlers[id.rawValue] = nil
    }

    fileprivate func dispatch(id: UInt32) {
        handlers[id]?()
    }

    private func installEventHandlerIfNeeded() {
        guard !handlerInstalled else { return }
        handlerInstalled = true

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            let id = hotKeyID.id
            DispatchQueue.main.async {
                HotKeyManager.shared.dispatch(id: id)
            }
            return noErr
        }, 1, &eventType, nil, nil)
    }
}

/// 물리 키 위치(keyCode) → 영문 대문자. 한글 등 어떤 입력 소스가 켜져 있어도
/// charactersIgnoringModifiers는 자모("ㅁ")를 돌려주므로 글자는 keyCode로 매핑한다.
enum KeyLetters {
    static let byKeyCode: [Int: Character] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
    ]
}
