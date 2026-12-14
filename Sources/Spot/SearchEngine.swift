import Foundation

/// 프로바이더 결과를 모아 fuzzy 점수 + frecency 부스트로 최종 랭킹.
final class SearchEngine {
    private let fileProvider = FileSearchProvider()
    private let clipboardProvider = ClipboardProvider()
    private let webSearchProvider = WebSearchProvider()
    private let emojiProvider = EmojiProvider()
    /// lazy 목록 밖에서 만들어 앱 시작 시 단축어 목록을 미리 받아 둔다
    private let shortcutsProvider = ShortcutsProvider()

    /// 동기 프로바이더 — 나열 순서가 정렬 전 기본 순서
    private lazy var syncProviders: [SearchProvider] = [
        CalculatorProvider(), webSearchProvider, AppProvider(), SystemSettingsProvider(),
        SystemActionProvider(), AwakeProvider(), DisplayProvider(), BrightnessScheduleProvider(), TimerProvider(),
        ProcessProvider(), shortcutsProvider, InputSourceProvider(),
        BookmarkProvider(), WindowCommandProvider(), SnippetProvider(),
    ]

    /// 전용 모드 비동기 프로바이더 — 이 순서로 검사한다:
    /// UI 요소(";"), 메뉴 항목(">"), 브라우저 탭("탭"/"tab"), 창 전환기("창전환"/"win"), eden 세션("eden")
    private let modeProviders: [ModeProvider] = [
        UIElementProvider(), MenuItemProvider(), TabProvider(), WindowSwitcherProvider(), EdenProvider(),
    ]

    init() {
        for provider in modeProviders {
            let handles = type(of: provider).handles
            provider.onResults = { [weak self] results in
                self?.onModeResults?(results, handles)
            }
        }
    }

    /// 파일 검색(비동기) 결과 콜백
    var onFileResults: (([SearchResult]) -> Void)? {
        get { fileProvider.onResults }
        set { fileProvider.onResults = newValue }
    }

    /// 전용 모드(비동기) 결과 콜백 — 기존 결과를 통째로 교체한다.
    /// 두 번째 인자는 결과를 낸 모드의 쿼리 판별 — 받는 쪽은 현재 쿼리가 아직 그 모드일 때만 반영한다.
    var onModeResults: ((_ results: [SearchResult], _ handles: (String) -> Bool) -> Void)?

    /// 동기 프로바이더 결과 (즉시 표시)
    func syncResults(for query: String) -> [SearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)

        guard !trimmed.isEmpty else {
            fileProvider.search("")
            return []
        }

        // 클립보드 모드는 전용 결과만
        if ClipboardProvider.isClipboardQuery(trimmed) {
            fileProvider.search("")
            return clipboardProvider.results(for: trimmed)
        }

        // 이모지 모드(":")도 전용
        if EmojiProvider.isEmojiQuery(trimmed) {
            fileProvider.search("")
            return emojiProvider.results(for: trimmed)
        }

        // UI 요소·메뉴 항목·탭·창 전환기·eden 모드도 전용 — 결과는 onModeResults 콜백으로
        if let mode = modeProviders.first(where: { type(of: $0).handles(trimmed) }) {
            fileProvider.search("")
            mode.search(trimmed)
            return []
        }

        var results = syncProviders.flatMap { $0.results(for: trimmed) }
        applyFrecencyBoost(to: &results)
        results.sort { $0.score > $1.score }
        appendWebFallbackIfNeeded(to: &results, query: trimmed)
        triggerFileSearchIfNeeded(results, query: trimmed)
        return results
    }

    /// 비동기 파일 결과를 기존 결과에 병합
    func merge(fileResults: [SearchResult], into current: [SearchResult]) -> [SearchResult] {
        guard !fileResults.isEmpty else { return current }
        var merged = current.filter { $0.kind != .file }
        var files = fileResults
        applyFrecencyBoost(to: &files)
        // 웹 폴백은 항상 마지막 유지
        let fallback = merged.last(where: { $0.kind == .webSearch && $0.score < 0 })
        merged.removeAll { $0.kind == .webSearch && $0.score < 0 }
        merged += files
        merged.sort { $0.score > $1.score }
        if let fallback { merged.append(fallback) }
        return merged
    }

    func recordSelection(_ result: SearchResult) {
        // 계산 결과와 UI 요소·브라우저 탭·창·eden 세션(일시적인 id라 재현 안 됨)은 학습 대상에서 제외.
        // 종료 대상 앱도 제외 — 자주 끈 앱이 `종료`에서 시스템 종료를 밀어내지 않게
        let unlearned: Set<ResultKind> = [.calculator, .uiElement, .browserTab, .window, .edenSession, .runningApp]
        guard !unlearned.contains(result.kind) else { return }
        FrecencyStore.shared.recordSelection(id: result.id)
    }

    // MARK: - 단계

    private func applyFrecencyBoost(to results: inout [SearchResult]) {
        for i in results.indices {
            results[i].score += FrecencyStore.shared.boost(id: results[i].id) * Score.frecencyWeight
        }
    }

    private func appendWebFallbackIfNeeded(to results: inout [SearchResult], query: String) {
        guard let fallback = webSearchProvider.fallbackResult(for: query),
              !results.contains(where: { $0.kind == .webSearch }) else { return }
        results.append(fallback)
    }

    /// 계산/웹 프리픽스 모드에서는 파일 검색이 소음이라 중단
    private func triggerFileSearchIfNeeded(_ results: [SearchResult], query: String) {
        let suppressed = results.contains { $0.kind == .calculator || ($0.kind == .webSearch && $0.score > 0) }
        fileProvider.search(suppressed ? "" : query)
    }
}
