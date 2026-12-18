import AppKit

/// 모니터 밝기·볼륨·대비 제어 명령 (MonitorControl 대체):
/// "밝기", "밝기 50", "밝기 +10", "밝기 lg 30", "볼륨 30", "대비 70", "음소거",
/// "밝기 진단"(제어 방법·실패 기록·미디어 키 상태 + 재스캔·로그 열기).
final class DisplayProvider: SearchProvider {
    private enum Command {
        case brightness, volume, contrast, mute
    }

    private static let keywords: [(words: [String], command: Command)] = [
        (["밝기", "brightness"], .brightness),
        (["볼륨", "volume", "모니터볼륨"], .volume),
        (["대비", "contrast", "명암"], .contrast),
        (["음소거", "mute"], .mute),
    ]

    /// 명령 뒤에 오면 진단 화면으로 가는 단어 ("밝기 진단", "볼륨 재스캔")
    private static let diagnoseWords: Set<String> = ["진단", "diag", "diagnose", "재스캔", "rescan"]

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm:ss"
        return f
    }()

    func results(for query: String) -> [SearchResult] {
        let parts = query.split(separator: " ").map(String.init)
        guard let first = parts.first else { return [] }

        var baseScore: Double?
        var command: Command?
        for (words, cmd) in Self.keywords {
            if let s = CommandKeywords.score(first, keywords: words), s > (baseScore ?? -.infinity) {
                baseScore = s
                command = cmd
            }
        }
        guard let baseScore, let command else { return [] }
        // "밝기 스케줄 …"은 BrightnessScheduleProvider 담당
        if parts.count >= 2, BrightnessScheduleProvider.scheduleWords.contains(parts[1].lowercased()) { return [] }

        // 모니터가 하나도 안 잡힌 상태가 진단이 가장 필요한 때라, 아래 "모니터 없음"보다 먼저 본다
        if parts.count == 2, Self.diagnoseWords.contains(parts[1].lowercased()) {
            return diagnosticResults(score: baseScore)
        }

        // 인자 파싱: 숫자(±상대 포함)는 값, 나머지는 모니터 이름 토큰
        var value: Int?
        var relative = false
        var target: String?
        for token in parts.dropFirst() {
            if let parsed = Self.parseValue(token) {
                value = parsed.value
                relative = parsed.relative
            } else if target == nil {
                target = token
            } else {
                return [] // 해석 안 되는 토큰이 있으면 담당 아님
            }
        }

        let manager = DisplayControlManager.shared
        let indices = manager.matching(target)
        // 이름 토큰이 아무 모니터와도 안 맞으면 담당 아님 (파일 검색 등에 양보)
        if target != nil && indices.isEmpty { return [] }

        if manager.monitors.isEmpty {
            return [SearchResult(
                id: "display:none", kind: .systemAction,
                title: "제어 가능한 외장 모니터 없음",
                subtitle: "모니터를 연결하면 밝기·볼륨을 제어할 수 있습니다",
                symbolName: "display.trianglebadge.exclamationmark",
                score: baseScore, action: { _ in })]
        }

        switch command {
        case .brightness: return brightnessResults(value: value, relative: relative, target: target, indices: indices, score: baseScore)
        case .volume: return volumeResults(value: value, relative: relative, target: target, indices: indices, score: baseScore)
        case .contrast: return contrastResults(value: value, relative: relative, target: target, indices: indices, score: baseScore)
        case .mute: return muteResults(target: target, indices: indices, score: baseScore)
        }
    }

    // MARK: - 결과 구성

    private func brightnessResults(value: Int?, relative: Bool, target: String?,
                                   indices: [Int], score: Double) -> [SearchResult] {
        let manager = DisplayControlManager.shared
        guard let value else {
            // 값 없음 → 현재 상태 표시
            return indices.map { index in
                let monitor = manager.monitors[index]
                return SearchResult(
                    id: "display:brightness:info:\(monitor.name)", kind: .systemAction,
                    title: "\(monitor.name) — 밝기 \(monitor.combinedBrightness)%",
                    subtitle: "\(monitor.methodLabel) · \"밝기 50\" 또는 \"밝기 +10\"으로 조절",
                    symbolName: "sun.max", score: score, action: { _ in })
            }
        }
        let valueText = relative ? (value >= 0 ? "+\(value)" : "\(value)") : "\(value)%"
        let names = indices.map { manager.monitors[$0].name }.joined(separator: ", ")
        return [SearchResult(
            id: "display:brightness:set", kind: .systemAction,
            title: "밝기 \(valueText)\(relative ? "" : "로 설정")",
            subtitle: names,
            symbolName: "sun.max.fill", score: score + 2,
            action: { _ in DisplayControlManager.shared.setBrightness(value, target: target, relative: relative) })]
    }

    private func volumeResults(value: Int?, relative: Bool, target: String?,
                               indices: [Int], score: Double) -> [SearchResult] {
        let manager = DisplayControlManager.shared
        let capable = indices.filter { manager.monitors[$0].volume != nil }
        guard !capable.isEmpty else {
            return [SearchResult(
                id: "display:volume:none", kind: .systemAction,
                title: "볼륨 제어 가능한 모니터 없음",
                subtitle: "DDC 하드웨어 제어가 되는 모니터만 지원됩니다 · " + Self.volumeRouteDiagnosis(),
                symbolName: "speaker.slash", score: score, action: { _ in })]
        }
        guard let value else {
            var results = capable.map { index in
                let monitor = manager.monitors[index]
                let volumeText = monitor.muted ? "음소거됨" : "볼륨 \(monitor.volume ?? 0)%"
                return SearchResult(
                    id: "display:volume:info:\(monitor.name)", kind: .systemAction,
                    title: "\(monitor.name) — \(volumeText)",
                    subtitle: "\"볼륨 30\" 또는 \"볼륨 +5\"로 조절",
                    symbolName: "speaker.wave.2", score: score, action: { _ in })
            }
            // 진단 행 — 볼륨 미디어 키가 지금 어디로 가는지 (다른 머신에서
            // "키가 안 먹는" 문제를 원격으로 판별할 수 있는 유일한 창구)
            results.append(SearchResult(
                id: "display:volume:route", kind: .systemAction,
                title: "볼륨 키 → " + Self.volumeRouteTargets(),
                subtitle: Self.volumeRouteDiagnosis(),
                symbolName: "keyboard", score: score - 0.1, action: { _ in }))
            return results
        }
        let valueText = relative ? (value >= 0 ? "+\(value)" : "\(value)") : "\(value)%"
        let names = capable.map { manager.monitors[$0].name }.joined(separator: ", ")
        return [SearchResult(
            id: "display:volume:set", kind: .systemAction,
            title: "모니터 볼륨 \(valueText)\(relative ? "" : "로 설정")",
            subtitle: names,
            symbolName: "speaker.wave.2.fill", score: score + 2,
            action: { _ in DisplayControlManager.shared.setVolume(value, target: target, relative: relative) })]
    }

    private func contrastResults(value: Int?, relative: Bool, target: String?,
                                 indices: [Int], score: Double) -> [SearchResult] {
        let manager = DisplayControlManager.shared
        let capable = indices.filter { manager.monitors[$0].contrast != nil }
        guard !capable.isEmpty else {
            return [SearchResult(
                id: "display:contrast:none", kind: .systemAction,
                title: "대비 제어 가능한 모니터 없음",
                subtitle: "DDC 하드웨어 제어가 되는 모니터만 지원됩니다",
                symbolName: "circle.lefthalf.filled", score: score, action: { _ in })]
        }
        guard let value else {
            return capable.map { index in
                let monitor = manager.monitors[index]
                return SearchResult(
                    id: "display:contrast:info:\(monitor.name)", kind: .systemAction,
                    title: "\(monitor.name) — 대비 \(monitor.contrast ?? 0)%",
                    subtitle: "\"대비 70\" 또는 \"대비 +5\"로 조절",
                    symbolName: "circle.lefthalf.filled", score: score, action: { _ in })
            }
        }
        let valueText = relative ? (value >= 0 ? "+\(value)" : "\(value)") : "\(value)%"
        let names = capable.map { manager.monitors[$0].name }.joined(separator: ", ")
        return [SearchResult(
            id: "display:contrast:set", kind: .systemAction,
            title: "대비 \(valueText)\(relative ? "" : "로 설정")",
            subtitle: names,
            symbolName: "circle.lefthalf.filled", score: score + 2,
            action: { _ in DisplayControlManager.shared.setContrast(value, target: target, relative: relative) })]
    }

    private func muteResults(target: String?, indices: [Int], score: Double) -> [SearchResult] {
        let manager = DisplayControlManager.shared
        let capable = indices.filter { manager.monitors[$0].isDDC }
        guard !capable.isEmpty else { return [] }
        let anyMuted = capable.contains { manager.monitors[$0].muted }
        let names = capable.map { manager.monitors[$0].name }.joined(separator: ", ")
        return [SearchResult(
            id: "display:mute", kind: .systemAction,
            title: anyMuted ? "모니터 음소거 해제" : "모니터 음소거",
            subtitle: names,
            symbolName: anyMuted ? "speaker.slash.fill" : "speaker.slash",
            score: score,
            action: { _ in DisplayControlManager.shared.toggleMute(target: target) })]
    }

    /// "밝기 진단" — 모니터별 제어 방법과 이유, DDC 쓰기 실패, 미디어 키 수신 상태,
    /// 그리고 재스캔·로그 열기 동작. 다른 머신에서 "밝기가 안 된다"를 원인별로 가르는 화면.
    private func diagnosticResults(score: Double) -> [SearchResult] {
        let manager = DisplayControlManager.shared
        let time = Self.timeFormatter
        var results: [SearchResult] = manager.monitors.map { monitor in
            let detail: String
            if monitor.isDDC {
                var parts = ["밝기 \(monitor.combinedBrightness)%",
                             monitor.volume != nil ? "볼륨 지원" : "볼륨 미지원"]
                if let failure = manager.writeFailures[monitor.name] {
                    parts.append("⚠️ 쓰기 실패 \(failure.count)회 (마지막 \(time.string(from: failure.last)))")
                } else {
                    parts.append("쓰기 실패 없음")
                }
                if monitor.displayID == nil {
                    parts.append("⚠️ 화면 매칭 실패 — 밝기 키가 모든 모니터에 적용됨")
                }
                detail = parts.joined(separator: " · ")
            } else {
                detail = monitor.diagnosis
            }
            return SearchResult(
                id: "display:diag:\(monitor.name)", kind: .systemAction,
                title: "\(monitor.name) — " + (monitor.isDDC ? "DDC 하드웨어 제어" : "감마 디밍 (소프트웨어)"),
                subtitle: detail,
                symbolName: monitor.isDDC ? "checkmark.circle" : "exclamationmark.triangle",
                score: score + 0.3, action: { _ in })
        }
        if results.isEmpty {
            results.append(SearchResult(
                id: "display:diag:none", kind: .systemAction,
                title: "외장 모니터를 찾지 못함",
                subtitle: "macOS가 외장 디스플레이를 보고하지 않음 — 케이블·모니터 입력 소스 확인",
                symbolName: "display.trianglebadge.exclamationmark", score: score + 0.3, action: { _ in }))
        }

        let keys = MediaKeyManager.shared
        let keyTitle: String
        let keySubtitle: String
        if !keys.isEnabled {
            keyTitle = "밝기·볼륨 키 꺼짐"
            keySubtitle = "메뉴바 메뉴의 \"모니터 밝기·볼륨 키\"로 켤 수 있습니다"
        } else if !keys.isRunning {
            keyTitle = "⚠️ 밝기·볼륨 키 비활성"
            keySubtitle = "시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용에서 Spot 허용 필요"
        } else {
            keyTitle = "밝기·볼륨 키 동작 중"
            keySubtitle = keys.lastKey.map { "마지막 수신: \($0.name) (\(time.string(from: $0.at)))" }
                ?? "아직 받은 키 없음 — 키를 눌러도 이 값이 안 바뀌면 키보드가 밝기 키를 보내지 않는 것 (fn 조합 확인)"
        }
        results.append(SearchResult(
            id: "display:diag:keys", kind: .systemAction,
            title: keyTitle, subtitle: keySubtitle,
            symbolName: "keyboard", score: score + 0.2, action: { _ in }))

        let scanned = manager.lastScan.map { "마지막 스캔 \(time.string(from: $0)) · " } ?? ""
        results.append(SearchResult(
            id: "display:diag:rescan", kind: .systemAction,
            title: "모니터 다시 검색",
            subtitle: scanned + "Enter로 DDC 지원 여부를 다시 판정 (케이블을 뽑지 않아도 됨)",
            symbolName: "arrow.clockwise", score: score + 0.1,
            action: { _ in
                SpotLog.info("사용자 요청 재스캔", .display)
                DisplayControlManager.shared.rescan()
            }))
        results.append(SearchResult(
            id: "display:diag:log", kind: .systemAction,
            title: "Spot 로그 열기",
            subtitle: "~/Library/Logs/Spot/spot.log",
            symbolName: "doc.text.magnifyingglass", score: score,
            action: { _ in
                if FileManager.default.fileExists(atPath: SpotLog.fileURL.path) {
                    NSWorkspace.shared.open(SpotLog.fileURL)
                } else {
                    NSWorkspace.shared.open(SpotLog.fileURL.deletingLastPathComponent())
                }
            }))
        return results
    }

    /// 볼륨 키가 향하는 곳 — 매칭/폴백된 모니터 이름들, 없으면 "시스템"
    private static func volumeRouteTargets() -> String {
        let manager = DisplayControlManager.shared
        let names = manager.volumeKeyTargetNames()
        if !names.isEmpty { return names.joined(separator: ", ") }
        // 소리는 모니터로 나가는데 그 모니터가 DDC로 안 잡힌 상태 — "시스템"이라고 하면 틀린 안내다
        let unreachable = manager.volumeKeyUnreachableNames()
        if !unreachable.isEmpty {
            return "⚠️ " + unreachable.joined(separator: ", ") + " — DDC로 잡히지 않아 조절 불가 (원인은 밝기 진단 참고)"
        }
        return "시스템 (모니터 대상 아님)"
    }

    /// 볼륨 키 라우팅의 판단 근거 한 줄
    private static func volumeRouteDiagnosis() -> String {
        let mediaKeys = MediaKeyManager.shared
        if mediaKeys.isEnabled && !mediaKeys.isRunning {
            return "⚠️ 미디어 키 비활성 — 시스템 설정 > 손쉬운 사용에서 Spot 허용 필요"
        }
        let audio = AudioOutputMonitor.shared
        let device = audio.deviceName ?? "없음"
        return "출력 장치: \(device)" + (audio.systemCanControlVolume ? " (시스템 제어 가능)" : "")
    }

    /// "50" → 절대, "+10"/"-10" → 상대
    private static func parseValue(_ token: String) -> (value: Int, relative: Bool)? {
        if token.hasPrefix("+") || token.hasPrefix("-") {
            guard let n = Int(token) else { return nil }
            return (n, true)
        }
        guard let n = Int(token), (0...100).contains(n) else { return nil }
        return (n, false)
    }
}
