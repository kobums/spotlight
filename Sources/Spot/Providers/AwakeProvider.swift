import Foundation

/// 잠자기 방지 세션 검색: "깨어있기", "awake 30분", "카페인 2시간" 등.
/// "<키워드> [시간]" 형태 — 시간이 없으면 무기한 세션.
final class AwakeProvider: SearchProvider {
    private static let keywords = ["깨어있기", "awake", "caffeine", "카페인", "커피"]

    func results(for query: String) -> [SearchResult] {
        let parts = query.split(separator: " ", maxSplits: 1)
        guard let first = parts.first,
              let baseScore = CommandKeywords.score(String(first), keywords: Self.keywords) else { return [] }

        let durationText = parts.count > 1 ? String(parts[1]) : ""
        let duration = TimeParser.duration(durationText)
        // 키워드 뒤에 붙은 텍스트가 시간으로 해석되지 않으면 담당 아님
        if !durationText.isEmpty && duration == nil { return [] }

        let manager = AwakeSessionManager.shared
        var out: [SearchResult] = []

        if manager.isActive {
            out.append(SearchResult(
                id: "awake:stop",
                kind: .systemAction,
                title: "깨어있기 해제",
                subtitle: manager.stateDescription ?? "",
                symbolName: "cup.and.saucer",
                score: baseScore + 1, // 세션 중엔 해제가 최우선
                action: { _ in AwakeSessionManager.shared.end() }
            ))
        }
        if let duration {
            out.append(SearchResult(
                id: "awake:timed",
                kind: .systemAction,
                title: "\(AwakeSessionManager.format(duration)) 동안 깨어있기",
                subtitle: "잠자기 방지 — 시간이 지나면 자동 해제",
                symbolName: "cup.and.saucer.fill",
                score: baseScore + 2, // 시간을 입력했으면 그게 의도
                action: { _ in AwakeSessionManager.shared.start(duration: duration) }
            ))
        } else {
            out.append(SearchResult(
                id: "awake:start",
                kind: .systemAction,
                title: "무기한 깨어있기",
                subtitle: "잠자기 방지 — 해제할 때까지 (예: \"awake 30분\")",
                symbolName: "cup.and.saucer.fill",
                score: baseScore,
                action: { _ in AwakeSessionManager.shared.start(duration: nil) }
            ))
        }
        return out
    }
}
