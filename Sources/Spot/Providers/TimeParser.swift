import Foundation

/// 런처 명령의 시간·시각 입력 해석 (깨어있기·타이머·알람·밝기 스케줄 공용).
enum TimeParser {
    /// "30분", "2시간", "1시간 30분", "90m", "2h", "30초", "45"(분 해석) → 초
    static func duration(_ text: String) -> TimeInterval? {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty else { return nil }
        if let n = Double(t), n > 0 { return n * 60 } // 숫자만 → 분

        let pattern = #"(\d+(?:\.\d+)?)\s*(시간|hours?|hrs?|h|분|minutes?|mins?|m|초|seconds?|secs?|s)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = t as NSString
        var total: TimeInterval = 0
        var matchedLength = 0
        for match in regex.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
            let value = Double(ns.substring(with: match.range(at: 1))) ?? 0
            let unit = ns.substring(with: match.range(at: 2))
            let isHour = unit.hasPrefix("시간") || unit.hasPrefix("h")
            let isSecond = unit == "초" || unit.hasPrefix("s")
            total += value * (isHour ? 3600 : isSecond ? 1 : 60)
            matchedLength += match.range.length
        }
        // 시간 표현 외의 잡음이 섞여 있으면 실패 처리 ("awake abc" 등)
        let stripped = t.replacingOccurrences(of: " ", with: "")
        guard total > 0, matchedLength >= stripped.count else { return nil }
        return total
    }

    /// 시각 → 0시부터 분. "15:30", "7:05", "7시", "7시30분", 앞에 "오전"/"오후"(am/pm) 토큰 허용.
    /// (알람·밝기 스케줄)
    static func clockTime(_ text: String) -> Int? {
        var t = text.trimmingCharacters(in: .whitespaces).lowercased()
        var pm: Bool?
        for (prefix, isPM) in [("오전", false), ("오후", true), ("am", false), ("pm", true)] where t.hasPrefix(prefix) {
            pm = isPM
            t = String(t.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        t = t.replacingOccurrences(of: " ", with: "")
        let pattern = #"^(\d{1,2})(?::(\d{2})|시(?:(\d{1,2})분|반)?)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else { return nil }
        func group(_ i: Int) -> Int? {
            Range(match.range(at: i), in: t).flatMap { Int(t[$0]) }
        }
        guard var hour = group(1) else { return nil }
        let minute = group(2) ?? group(3) ?? (t.hasSuffix("반") ? 30 : 0)
        if let pm {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (pm ? 12 : 0)
        }
        guard hour < 24, minute < 60 else { return nil }
        return hour * 60 + minute
    }
}
