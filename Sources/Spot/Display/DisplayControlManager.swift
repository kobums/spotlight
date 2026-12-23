import AppKit
import CoreGraphics

/// 모니터 밝기·볼륨 제어 통합 계층 (MonitorControl 대체).
///
/// 모니터별 제어 방법을 자동 판정한다: DDC에 응답하면 하드웨어 제어, 아니면 감마 디밍.
/// DDC 통신은 수십 ms라 전용 직렬 큐에서 하고, 캐시(monitors)는 메인 스레드 전용이다.
///
/// 값 계산·캐시 갱신을 메인에서 즉시 끝내고 하드웨어 쓰기만 큐로 넘기는 구조라,
/// 밝기 키를 꾹 눌러 반복 입력이 쏟아져도 단계가 누락되지 않는다.
final class DisplayControlManager {
    static let shared = DisplayControlManager()

    enum Method {
        case ddc(CFTypeRef)              // 하드웨어 (밝기·볼륨)
        case gamma(CGDirectDisplayID)    // 소프트웨어 디밍 (밝기만)
    }

    struct Monitor {
        let name: String
        let method: Method
        /// 화면 좌표 매칭용. DDC 모니터도 EDID로 역추적해 채운다.
        let displayID: CGDirectDisplayID?
        var brightness: Int   // 0~100 캐시
        var volume: Int?      // DDC 모니터 중 볼륨 VCP를 지원하는 것만, 0~100 캐시
        var contrast: Int?    // DDC 모니터 중 대비 VCP를 지원하는 것만, 0~100 캐시
        var muted: Bool
        /// 결합 디밍 — DDC 밝기 0 밑으로 계속 내릴 때의 감마 스케일 (100 = 없음).
        /// MonitorControl의 "hardware+software dimming" 방식. DDC 모니터 전용.
        var swDim: Int = 100
        /// 진단용 한 줄 — 감마 모니터는 DDC로 못 잡은 이유 (`밝기 진단`에 표시)
        var diagnosis: String = ""

        var isDDC: Bool { if case .ddc = method { return true }; return false }
        var methodLabel: String { isDDC ? "DDC" : "감마" }

        /// 표시용 결합 밝기 — 0~100은 백라이트, 0 미만은 결합 디밍(감마) 구간.
        /// 백라이트 0에서 멈춘 값만 보여주면 디밍 중에도 "0%"로 고정돼 실제 화면
        /// 밝기와 어긋난다. 범위: (GammaDimmer.minPercent - 100)~100.
        var combinedBrightness: Int { brightness + swDim - 100 }
    }

    /// 미디어 키 HUD 등에 돌려줄 조작 결과
    struct Feedback {
        enum Kind { case brightness, volume, contrast }
        let kind: Kind
        let name: String
        let value: Int
        let muted: Bool
        let displayID: CGDirectDisplayID?
    }

    /// 메인 스레드 전용 캐시
    private(set) var monitors: [Monitor] = []

    /// DDC 쓰기 실패 기록 (모니터 이름 → 횟수·마지막 시각). 메인 전용.
    /// 쓰기 실패는 캐시만 바뀌고 화면은 그대로인 상태라, 기록이 없으면 사용자에게는
    /// "키가 안 먹는다"로만 보인다. 재스캔해도 지우지 않는다 (같은 모니터면 같은 이름).
    private(set) var writeFailures: [String: (count: Int, last: Date)] = [:]
    /// 마지막 스캔 시각 — 진단 화면에서 "언제 기준 정보인가"를 보여준다
    private(set) var lastScan: Date?

    /// 사용자가 밝기를 직접 바꿨을 때 (런처 명령·슬라이더·미디어 키). 밝기 스케줄이
    /// "이 구간은 사용자가 정했다"를 알아채는 데 쓴다. 스케줄 자신의 적용은 부르지 않는다.
    var onUserBrightnessChange: (() -> Void)?
    /// 스캔으로 모니터 목록이 새로 잡혔을 때 (시작·연결·잠자기 해제 후 재스캔)
    var onMonitorsChanged: (() -> Void)?
    /// 재프로브로 모니터가 감마에서 DDC로 승격됐을 때 — onMonitorsChanged 직전에 불린다.
    /// 감마로 적용해 둔 스케줄 밝기는 승격과 함께 걷히므로 스케줄이 다시 적용해야 한다.
    var onMonitorsPromoted: (() -> Void)?

    private let queue = DispatchQueue(label: "spot.display", qos: .userInitiated)
    private let gamma = GammaDimmer()
    /// 조작 피드백 표시기 — 미디어 키·런처 명령 공용 (패널이 하나라 첫 대상 모니터에 띄운다)
    private let hud = DisplayHUD()
    private var rescanWork: DispatchWorkItem?

    /// 스캔 뒤에도 DDC로 못 잡은 모니터가 남았을 때 다시 프로브하는 간격(초, 직전 스캔 기준).
    ///
    /// 모니터는 연결·잠자기 해제 직후 몇 초간 DDC에 답하지 않을 수 있다. 스캔이 한 번뿐이던
    /// 때는 그 순간의 실패가 다음 재연결까지 굳어, 멀쩡한 LG HDR 4K가 감마(볼륨 제어 불가)로
    /// 남고 볼륨 키가 죽었다 (2026-12-06, 12-18 로그 — 깨어난 지 4초 뒤 스캔에서 무응답,
    /// 같은 모니터가 이후에는 정상 응답).
    private static let retryDelays: [TimeInterval] = [3, 8, 20, 45]
    private var retryAttempt = 0
    private var retryWork: DispatchWorkItem?
    /// 볼륨 키가 계기가 된 마지막 재프로브 시각 (키 연타로 스캔이 쏟아지지 않게)
    private var lastKeyReprobe: Date?
    /// 볼륨 키 재프로브 사이에 둘 최소 간격. 소득 없이 반복되면 두 배씩 늘린다 —
    /// DDC를 아예 지원하지 않는 모니터(HDMI TV 등)가 출력 장치일 때 볼륨 키를 쓰는 내내
    /// 스캔이 도는 것을 막는다. 일반 스캔이나 승격이 일어나면 처음 값으로 돌아간다.
    private static let keyReprobeBaseInterval: TimeInterval = 10
    private static let keyReprobeMaxInterval: TimeInterval = 300
    private var keyReprobeInterval = keyReprobeBaseInterval

    /// 스캔의 계기. full이 아니면 "나아졌을 때만 반영"한다.
    private enum ScanKind {
        case full        // 시작·재구성·사용자 요청 — 캐시를 통째로 새로 짠다
        case retry       // 예약된 재프로브
        case volumeKey   // 볼륨 키가 계기인 재프로브 — 예약된 재프로브 사슬은 건드리지 않는다

        var label: String {
            switch self {
            case .full: return "스캔"
            case .retry: return "재프로브"
            case .volumeKey: return "재프로브(볼륨 키)"
            }
        }
    }

    private init() {
        AudioOutputMonitor.shared.start()
        rescan()
        // 모니터 연결/해제·해상도 변경 감지 → 재스캔 (연속 이벤트 디바운스)
        CGDisplayRegisterReconfigurationCallback({ _, _, userInfo in
            guard let userInfo else { return }
            Unmanaged<DisplayControlManager>.fromOpaque(userInfo).takeUnretainedValue().scheduleRescan()
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func scheduleRescan() {
        rescanWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rescan() }
        rescanWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    // MARK: - 스캔

    /// 외장 모니터 열거 + DDC 프로브 + 초기 상태 읽기.
    /// 느린 I²C 프로브는 큐에서, 조립·캐시 갱신은 메인에서 한다.
    func rescan() {
        retryWork?.cancel()
        retryWork = nil
        retryAttempt = 0
        keyReprobeInterval = Self.keyReprobeBaseInterval
        scan(.full)
    }

    private func scan(_ kind: ScanKind) {
        queue.async { [weak self] in
            guard let self else { return }
            let probes: [DDCProbe] = DDCService.externalDisplays().map { display in
                // 밝기가 읽히는 서비스만 하드웨어 제어로 채택
                let brightness = DDCService.read(display.avService, vcp: DDCService.VCP.brightness)
                guard let brightness else { return DDCProbe(display: display, brightness: nil, volume: nil, contrast: nil, muted: false) }
                return DDCProbe(
                    display: display,
                    brightness: Self.percent(brightness),
                    volume: DDCService.read(display.avService, vcp: DDCService.VCP.volume).map(Self.percent),
                    contrast: DDCService.read(display.avService, vcp: DDCService.VCP.contrast).map(Self.percent),
                    muted: DDCService.read(display.avService, vcp: DDCService.VCP.mute)
                        .map { $0.current == DDCService.muteOn } ?? false)
            }
            DispatchQueue.main.async { self.assemble(probes, kind: kind) }
        }
    }

    /// 다음 재프로브 예약. 정해진 횟수를 다 쓰면 그만둔다 (DDC를 아예 지원하지 않는
    /// 모니터는 끝까지 감마로 남는 것이 정상이다).
    private func scheduleRetry() {
        retryWork?.cancel()
        retryWork = nil
        guard retryAttempt < Self.retryDelays.count else { return }
        let delay = Self.retryDelays[retryAttempt]
        retryAttempt += 1
        let work = DispatchWorkItem { [weak self] in self?.scan(.retry) }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// DDC로 제어되고 화면까지 짝지어진 모니터 수 — 재프로브가 나아졌는지 재는 기준
    private static func resolvedCount(_ monitors: [Monitor]) -> Int {
        monitors.filter { $0.isDDC && $0.displayID != nil }.count
    }

    private struct DDCProbe {
        let display: DDCService.ExternalDisplay
        let brightness: Int?   // nil = DDC 미지원
        let volume: Int?
        let contrast: Int?
        let muted: Bool
    }

    /// DDC 프로브 결과 + 감마 폴백을 합쳐 캐시를 재구성 (메인 전용)
    private func assemble(_ probes: [DDCProbe], kind: ScanKind) {
        let external = Self.onlineExternalDisplays()
        var claimed = Set<CGDirectDisplayID>()
        var unresponsive = Set<CGDirectDisplayID>()   // DDC 서비스는 있는데 읽기에 무응답
        var result: [Monitor] = []

        for probe in probes {
            let displayID = probe.display.identity.flatMap { identity in
                external.first { Self.matches($0, identity) }
            }
            guard let brightness = probe.brightness else {
                if let displayID { unresponsive.insert(displayID) }
                continue
            }
            if let displayID { claimed.insert(displayID) }
            result.append(Monitor(
                name: displayID.flatMap(Self.displayName) ?? probe.display.identity?.productName ?? "외장 모니터",
                method: .ddc(probe.display.avService),
                displayID: displayID,
                brightness: brightness,
                volume: probe.volume,
                contrast: probe.contrast,
                muted: probe.muted))
        }

        // DDC로 못 잡은 외장 디스플레이 → 감마 디밍
        for displayID in external where !claimed.contains(displayID) {
            result.append(Monitor(
                name: Self.displayName(displayID) ?? "외장 모니터",
                method: .gamma(displayID),
                displayID: displayID,
                brightness: gamma.brightness(of: displayID),
                volume: nil,
                contrast: nil,
                muted: false,
                diagnosis: Self.gammaReason(unresponsive: unresponsive.contains(displayID),
                                            ddcServices: probes.count)))
        }

        // 감마로 떨어졌거나 화면과 짝짓지 못한 모니터가 있으면 잠시 뒤 다시 프로브한다
        let incomplete = DDCService.available
            && result.contains { !$0.isDDC || $0.displayID == nil }
        let reprobe = kind != .full
        if reprobe, Self.resolvedCount(result) <= Self.resolvedCount(monitors) {
            // 달라진 게 없다 — 캐시(그 사이 사용자가 바꾼 값 포함)를 그대로 둔다
            if kind == .retry {
                if incomplete, retryAttempt < Self.retryDelays.count {
                    scheduleRetry()
                } else {
                    // 사슬이 실제로 돌았는지 로그로 알 수 있게 끝에 한 줄만 남긴다
                    SpotLog.info("모니터 재프로브 \(retryAttempt)회 — 변화 없음", .display)
                }
            }
            return
        }
        if reprobe {
            keyReprobeInterval = Self.keyReprobeBaseInterval
            onMonitorsPromoted?()
        }

        // DDC로 승격된 화면에 감마 디밍이 남아 있으면 백라이트와 겹쳐 이중으로
        // 어두워진다. 걷어내고 나머지만 되살린다.
        var promoted = false
        for displayID in claimed where gamma.forget(displayID) { promoted = true }
        if promoted { CGDisplayRestoreColorSyncSettings() }

        monitors = result
        lastScan = Date()
        gamma.reapplyAll()
        onMonitorsChanged?()

        let summary = result.map { monitor in
            monitor.isDDC
                ? "\(monitor.name): DDC 밝기 \(monitor.brightness)%"
                : "\(monitor.name): 감마 (\(monitor.diagnosis))"
        }
        SpotLog.info("모니터 \(kind.label) — 외장 \(external.count)대, DDC 서비스 \(probes.count)개"
                     + (summary.isEmpty ? "" : " · " + summary.joined(separator: " · ")), .display)
        if incomplete, kind != .volumeKey { scheduleRetry() }
    }

    /// 감마로 떨어진 이유 한 줄 (진단 표시·로그용)
    private static func gammaReason(unresponsive: Bool, ddcServices: Int) -> String {
        if !DDCService.available { return "DDC API를 찾지 못함 (macOS 비공개 심볼 변경)" }
        if unresponsive { return "DDC 읽기 무응답 (5회 재시도 실패) — 모니터 OSD에서 DDC/CI 켜짐 확인" }
        if ddcServices == 0 { return "DDC 경로 없음 — 독·어댑터 경유이거나 HDMI 포트가 DDC를 막음" }
        return "DDC 서비스가 이 화면과 연결되지 않음 (EDID 불일치 또는 무응답)"
    }

    /// DDC 쓰기를 큐에 예약하고, 실패하면 메인에서 기록·로그한다.
    private func writeDDC(_ service: CFTypeRef, vcp: UInt8, value: Int, monitor name: String) {
        queue.async { [weak self] in
            guard !DDCService.write(service, vcp: vcp, value: value) else { return }
            DispatchQueue.main.async { self?.recordWriteFailure(name, vcp: vcp, value: value) }
        }
    }

    private func recordWriteFailure(_ name: String, vcp: UInt8, value: Int) {
        let previous = writeFailures[name]
        writeFailures[name] = ((previous?.count ?? 0) + 1, Date())
        // 키를 꾹 누르면 실패가 연달아 쏟아지므로 로그는 5초에 한 번만
        if previous.map({ Date().timeIntervalSince($0.last) > 5 }) ?? true {
            SpotLog.error("DDC 쓰기 실패 — \(name) VCP 0x\(String(vcp, radix: 16)) = \(value)"
                          + " (누적 \(writeFailures[name]?.count ?? 1)회)", .display)
        }
    }

    /// EDID 신원 ↔ CGDirectDisplayID 대조. 세 값 모두 EDID에서 오므로 정확히 일치한다.
    private static func matches(_ displayID: CGDirectDisplayID, _ identity: DDCService.Identity) -> Bool {
        CGDisplayVendorNumber(displayID) == identity.vendor
            && CGDisplayModelNumber(displayID) == identity.model
            && CGDisplaySerialNumber(displayID) == identity.serial
    }

    // MARK: - 검색 명령용 제어 (이름 토큰 대상)

    /// 밝기 설정. target이 nil이면 전체. relative면 value를 증감량으로 해석.
    func setBrightness(_ value: Int, target: String?, relative: Bool) {
        let feedback = setBrightnessCore(value, target: target, relative: relative)
        if let feedback { hud.show(feedback) }
        onUserBrightnessChange?()
    }

    /// 밝기 스케줄 적용 — 런처 명령과 같은 경로(DDC·감마 모두)지만 HUD를 띄우지 않고
    /// 사용자 조작으로 기록하지 않는다. 대상 모니터가 없으면 false.
    @discardableResult
    func applyScheduledBrightness(_ value: Int) -> Bool {
        setBrightnessCore(value, target: nil, relative: false) != nil
    }

    private func setBrightnessCore(_ value: Int, target: String?, relative: Bool) -> Feedback? {
        var feedback: Feedback?
        for index in matching(target) {
            // 절대값 지정은 결합 디밍을 걷어내고 그 값으로 — "밝기 50"은 항상 백라이트 50
            if !relative { setSwDim(at: index, to: 100) }
            let applied = applyBrightness(at: index, to: relative ? monitors[index].brightness + value : value)
            if feedback == nil {
                feedback = Feedback(kind: .brightness, name: monitors[index].name,
                                    value: applied, muted: false, displayID: monitors[index].displayID)
            }
        }
        return feedback
    }

    /// 대비 설정 (DDC 대비 VCP를 지원하는 모니터만)
    func setContrast(_ value: Int, target: String?, relative: Bool) {
        var feedback: Feedback?
        for index in matching(target) {
            guard let current = monitors[index].contrast else { continue }
            let applied = applyContrast(at: index, to: relative ? current + value : value)
            if feedback == nil {
                feedback = Feedback(kind: .contrast, name: monitors[index].name,
                                    value: applied, muted: false, displayID: monitors[index].displayID)
            }
        }
        if let feedback { hud.show(feedback) }
    }

    /// 볼륨 설정 (DDC 볼륨을 지원하는 모니터만)
    func setVolume(_ value: Int, target: String?, relative: Bool) {
        var feedback: Feedback?
        for index in matching(target) {
            guard let current = monitors[index].volume else { continue }
            let applied = applyVolume(at: index, to: relative ? current + value : value)
            if feedback == nil {
                feedback = Feedback(kind: .volume, name: monitors[index].name,
                                    value: applied, muted: false, displayID: monitors[index].displayID)
            }
        }
        if let feedback { hud.show(feedback) }
    }

    /// 음소거 토글 (DDC 모니터만)
    func toggleMute(target: String?) {
        var feedback: Feedback?
        for index in matching(target) where monitors[index].isDDC {
            let muted = !monitors[index].muted
            applyMute(at: index, to: muted)
            if feedback == nil {
                feedback = Feedback(kind: .volume, name: monitors[index].name,
                                    value: monitors[index].volume ?? 0, muted: muted,
                                    displayID: monitors[index].displayID)
            }
        }
        if let feedback { hud.show(feedback) }
    }

    /// 이름 토큰으로 모니터 선택 ("lg" → "LG HDR 4K"). nil이면 전체.
    func matching(_ target: String?) -> [Int] {
        guard let target, !target.isEmpty else { return Array(monitors.indices) }
        let lowered = target.lowercased()
        return monitors.indices.filter { monitors[$0].name.lowercased().contains(lowered) }
    }

    // MARK: - 메뉴바 슬라이더용 제어 (HUD 없음 — 슬라이더 자체가 피드백)

    /// 밝기 슬라이더. 절대값 — 0 이상은 백라이트(디밍 해제), 0 미만은 결합 디밍 구간.
    func setBrightness(at index: Int, to value: Int) {
        guard monitors.indices.contains(index) else { return }
        if monitors[index].isDDC {
            setSwDim(at: index, to: min(100, 100 + value))
        }
        applyBrightness(at: index, to: max(0, value))
        onUserBrightnessChange?()
    }

    /// 볼륨 슬라이더 (음소거 상태면 해제된다)
    func setVolume(at index: Int, to value: Int) {
        guard monitors.indices.contains(index) else { return }
        applyVolume(at: index, to: value)
    }

    // MARK: - 미디어 키용 제어 (디스플레이 대상)

    /// 밝기 상대 조절. 내장 화면이면 그 화면만 바꾸고 외장 모니터는 건드리지 않는다.
    /// displayID가 nil이거나 외장인데 못 찾으면 전체 모니터.
    /// 제어 대상이 하나도 없으면 nil — 호출자가 이벤트를 시스템에 넘기면 된다.
    @discardableResult
    func adjustBrightness(by delta: Int, displayID: CGDirectDisplayID?) -> Feedback? {
        // 미러링 중에는 내장 화면만 대상으로 잡힐 수 있어 기존처럼 외장 모니터를 조절한다
        if let displayID, CGDisplayIsBuiltin(displayID) != 0, CGDisplayIsInMirrorSet(displayID) == 0 {
            guard let value = BuiltInBrightness.adjust(by: delta, display: displayID) else { return nil }
            // 밝기 스케줄은 외장 모니터 전용이라 onUserBrightnessChange를 부르지 않는다
            let feedback = Feedback(kind: .brightness, name: Self.displayName(displayID) ?? "내장 디스플레이",
                                    value: value, muted: false, displayID: displayID)
            hud.show(feedback)
            return feedback
        }
        let indices = targeting(displayID)
        guard !indices.isEmpty else { return nil }
        var feedback: Feedback?
        for index in indices {
            let value = applyBrightness(at: index, to: monitors[index].brightness + delta)
            if feedback == nil {
                feedback = Feedback(kind: .brightness, name: monitors[index].name,
                                    value: value, muted: false, displayID: monitors[index].displayID)
            }
        }
        if let feedback { hud.show(feedback) }
        onUserBrightnessChange?()
        return feedback
    }

    /// 볼륨 미디어 키. 대상은 커서 위치가 아니라 **기본 오디오 출력 장치와 이름이
    /// 일치하는 모니터** (MonitorControl의 오디오 장치 매칭 방식) — 소리는 커서와
    /// 무관하게 한 곳으로 나가므로 밝기와 같은 화면별 라우팅을 쓰면 안 된다.
    /// 매칭 모니터가 없으면 nil — 호출자가 이벤트를 시스템에 넘긴다 (내장 스피커 등).
    @discardableResult
    func adjustVolume(by delta: Int) -> Feedback? {
        let indices = audioTargets().filter { monitors[$0].volume != nil }
        guard !indices.isEmpty else {
            reprobeAudioMonitorIfNeeded()
            return nil
        }
        var feedback: Feedback?
        for index in indices {
            let value = applyVolume(at: index, to: (monitors[index].volume ?? 0) + delta)
            if feedback == nil {
                feedback = Feedback(kind: .volume, name: monitors[index].name,
                                    value: value, muted: false, displayID: monitors[index].displayID)
            }
        }
        if let feedback { hud.show(feedback) }
        return feedback
    }

    /// 음소거 미디어 키. 볼륨과 같은 오디오 장치 매칭. 매칭 없으면 nil.
    @discardableResult
    func toggleMute() -> Feedback? {
        let indices = audioTargets()
        guard !indices.isEmpty else {
            reprobeAudioMonitorIfNeeded()
            return nil
        }
        var feedback: Feedback?
        for index in indices {
            let muted = !monitors[index].muted
            applyMute(at: index, to: muted)
            if feedback == nil {
                feedback = Feedback(kind: .volume, name: monitors[index].name,
                                    value: monitors[index].volume ?? 0, muted: muted,
                                    displayID: monitors[index].displayID)
            }
        }
        if let feedback { hud.show(feedback) }
        return feedback
    }

    /// 볼륨·음소거 키의 대상 모니터.
    ///
    /// 1순위: 기본 오디오 출력 장치와 이름이 일치하는 모니터 (공백·숫자 무시 비교).
    ///        그 모니터가 DDC로 안 잡혀 있으면 빈 배열 — 다른 모니터로 돌리지 않는다.
    ///        소리가 LG로 나가는데 LG가 감마로 잡혔다고 DELL의 볼륨을 바꾸면, HUD는
    ///        움직이는데 소리는 그대로라 원인을 알 수 없게 된다 (2026-12-18).
    /// 2순위: 이름이 일치하는 모니터가 아예 없고 시스템도 그 장치의 볼륨을 못 다루면
    ///        (DP/HDMI 오디오, 다중 출력 기기) 볼륨 지원 DDC 모니터 전체 — 모니터가
    ///        오디오 쪽 이름을 화면과 다르게 신고하는 기종에서 키가 통째로 죽는 것을 막는다.
    /// 빈 배열: 시스템이 제어 가능한 장치(내장 스피커·에어팟 등) — 이벤트를 양보한다.
    private func audioTargets() -> [Int] {
        let audio = AudioOutputMonitor.shared
        let named = audioNamedMonitors()
        if !named.isEmpty {
            let ddc = named.filter { monitors[$0].isDDC }
            if !ddc.isEmpty || audio.systemCanControlVolume { return ddc }
            // 이름이 일치하는 것이 감마 항목뿐이어도, 화면과 짝짓지 못한 DDC 항목이 있으면
            // 같은 모니터가 둘로 갈려 잡힌 것일 수 있다 (DDC 항목은 이름을 못 얻어
            // "외장 모니터"가 된다). 그 항목까지 막으면 전에는 되던 구성에서 키가 죽는다.
            return monitors.indices.filter { monitors[$0].displayID == nil && monitors[$0].volume != nil }
        }
        if !audio.systemCanControlVolume {
            return monitors.indices.filter { monitors[$0].volume != nil }
        }
        return []
    }

    /// 기본 오디오 출력 장치와 이름이 일치하는 모니터 (제어 방법 무관)
    private func audioNamedMonitors() -> [Int] {
        guard let deviceName = AudioOutputMonitor.shared.deviceName else { return [] }
        let device = AudioOutputMonitor.normalized(deviceName)
        return monitors.indices.filter { AudioOutputMonitor.normalized(monitors[$0].name) == device }
    }

    /// 볼륨 키를 받았는데 소리가 나가는 모니터가 DDC로 안 잡혀 있으면 다시 프로브한다.
    /// 예약된 재프로브가 다 끝난 뒤에야 모니터가 응답하기 시작한 경우의 안전망 —
    /// 첫 키는 못 살리지만 다음 키부터는 동작한다. 간격은 10초에서 시작해 소득이 없으면
    /// 두 배씩(최대 5분) 늘어난다. 시스템이 볼륨을 다루는 장치면 키가 제대로 넘어간
    /// 것이므로 하지 않는다.
    private func reprobeAudioMonitorIfNeeded() {
        guard !volumeKeyUnreachableNames().isEmpty else { return }
        if let last = lastKeyReprobe {
            guard Date().timeIntervalSince(last) >= keyReprobeInterval else { return }
            keyReprobeInterval = min(Self.keyReprobeMaxInterval, keyReprobeInterval * 2)
        }
        lastKeyReprobe = Date()
        SpotLog.info("볼륨 키 — 출력 장치 \(AudioOutputMonitor.shared.deviceName ?? "?")의 모니터가 DDC로 안 잡혀 있어 재프로브", .display)
        scan(.volumeKey)
    }

    /// 볼륨 키가 지금 어디로 가는지 — 런처 진단 표시용
    func volumeKeyTargetNames() -> [String] {
        audioTargets().map { monitors[$0].name }
    }

    /// 소리가 나가는데 DDC로 안 잡혀 볼륨 키가 닿지 못하는 모니터 — 런처 진단 표시용
    func volumeKeyUnreachableNames() -> [String] {
        // 시스템이 볼륨을 다루는 장치거나 키가 갈 곳이 있으면 닿지 못하는 것이 아니다
        guard !AudioOutputMonitor.shared.systemCanControlVolume, audioTargets().isEmpty else { return [] }
        return audioNamedMonitors().filter { !monitors[$0].isDDC }.map { monitors[$0].name }
    }

    /// 해당 외장 디스플레이의 모니터 인덱스. 못 찾으면 전체를 대상으로 한다
    /// (연결 직후 재스캔 전이거나 미러링 중일 때 키가 죽지 않게).
    private func targeting(_ displayID: CGDirectDisplayID?) -> [Int] {
        guard let displayID else { return Array(monitors.indices) }
        let matched = monitors.indices.filter { monitors[$0].displayID == displayID }
        return matched.isEmpty ? Array(monitors.indices) : matched
    }

    // MARK: - 적용 (메인에서 캐시 갱신 → 큐에서 하드웨어 쓰기)

    /// 새 밝기를 캐시에 반영하고 하드웨어 쓰기를 예약.
    /// 실제 적용된 **결합 밝기**(combinedBrightness, 디밍 구간이면 음수)를 돌려준다.
    ///
    /// DDC 모니터는 결합 디밍(MonitorControl 방식)을 지원한다: 요청 값이 0 밑이면
    /// 백라이트 최저에서 멈추지 않고 감마로 이어서 어두워지고, 올릴 때는 감마부터
    /// 원복한 뒤 백라이트를 올린다. 감마가 남아 있는 동안 밝기 캐시는 0이다.
    @discardableResult
    private func applyBrightness(at index: Int, to value: Int) -> Int {
        switch monitors[index].method {
        case .ddc(let service):
            var value = value
            // 올리기: 남아 있는 감마 디밍을 먼저 걷어낸다
            if value > 0, monitors[index].swDim < 100 {
                let restored = min(100, monitors[index].swDim + value)
                value -= restored - monitors[index].swDim
                setSwDim(at: index, to: restored)
            }
            let clamped = max(0, min(100, value))
            // 내리기: DDC 0 밑으로 남는 몫은 감마로
            if value < 0 {
                setSwDim(at: index, to: monitors[index].swDim + value)
            }
            if clamped != monitors[index].brightness || value >= 0 {
                monitors[index].brightness = clamped
                writeDDC(service, vcp: DDCService.VCP.brightness, value: clamped, monitor: monitors[index].name)
            }
            return monitors[index].combinedBrightness
        case .gamma(let displayID):
            // 감마는 화면이 완전히 검어지면 조작 불능이 되므로 하한을 둔다
            let clamped = max(GammaDimmer.minPercent, min(100, value))
            monitors[index].brightness = clamped
            gamma.setBrightness(clamped, of: displayID)
            return clamped
        }
    }

    /// DDC 모니터의 결합 디밍 감마 적용 (displayID를 모르면 조용히 무시)
    private func setSwDim(at index: Int, to value: Int) {
        guard let displayID = monitors[index].displayID else { return }
        let clamped = max(GammaDimmer.minPercent, min(100, value))
        guard clamped != monitors[index].swDim else { return }
        monitors[index].swDim = clamped
        if clamped == 100 {
            gamma.reset(displayID)
        } else {
            gamma.setBrightness(clamped, of: displayID)
        }
    }

    @discardableResult
    private func applyVolume(at index: Int, to value: Int) -> Int {
        guard case .ddc(let service) = monitors[index].method else { return monitors[index].volume ?? 0 }
        let clamped = max(0, min(100, value))
        monitors[index].volume = clamped
        monitors[index].muted = false
        writeDDC(service, vcp: DDCService.VCP.volume, value: clamped, monitor: monitors[index].name)
        return clamped
    }

    @discardableResult
    private func applyContrast(at index: Int, to value: Int) -> Int {
        guard case .ddc(let service) = monitors[index].method else { return monitors[index].contrast ?? 0 }
        let clamped = max(0, min(100, value))
        monitors[index].contrast = clamped
        writeDDC(service, vcp: DDCService.VCP.contrast, value: clamped, monitor: monitors[index].name)
        return clamped
    }

    private func applyMute(at index: Int, to muted: Bool) {
        guard case .ddc(let service) = monitors[index].method else { return }
        monitors[index].muted = muted
        writeDDC(service, vcp: DDCService.VCP.mute,
                 value: muted ? DDCService.muteOn : DDCService.muteOff, monitor: monitors[index].name)
    }

    // MARK: - 내부

    private static func percent(_ value: (current: Int, max: Int)) -> Int {
        guard value.max > 0 else { return value.current }
        return Int((Double(value.current) / Double(value.max) * 100).rounded())
    }

    private static func onlineExternalDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        return Array(ids.prefix(Int(count))).filter { CGDisplayIsBuiltin($0) == 0 }
    }

    private static func displayName(_ display: CGDirectDisplayID) -> String? {
        NSScreen.withDisplayID(display)?.localizedName
    }
}
