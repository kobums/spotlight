import Foundation

/// 전용 모드 비동기 프로바이더(UI 요소·메뉴 항목·브라우저 탭·창 전환·eden 세션) 공통 인터페이스.
/// 자기 쿼리면 다른 프로바이더와 섞이지 않고, 수집이 끝난 결과를 onResults로 통째로 넘긴다.
protocol ModeProvider: AnyObject {
    /// 이 모드가 맡는 쿼리인지 (접두사·키워드). 결과가 늦게 와도 쿼리가 아직 이 모드일 때만 반영한다.
    static func handles(_ query: String) -> Bool

    /// 수집이 비동기라 결과는 항상 콜백으로 전달 (메인 스레드)
    var onResults: (([SearchResult]) -> Void)? { get set }

    func search(_ query: String)
}

extension ModeProvider {
    /// 항상 다음 런루프에 전달 — syncResults 반환값이 콜백 결과를 덮어쓰지 않게
    func deliver(_ results: [SearchResult]) {
        DispatchQueue.main.async { [weak self] in
            self?.onResults?(results)
        }
    }
}

/// 모드 프로바이더의 비동기 수집 + 짧은 캐시.
///
/// 수집은 한 번에 하나만 백그라운드에서 돈다. 수집 중에 들어온 쿼리는 마지막 것만 남겨 두었다가
/// 수집이 끝나면 그 쿼리로 completion을 한 번 부른다(메인 스레드).
final class CollectionCache<Item, Query> {
    private(set) var items: [Item] = []

    private let lifetime: TimeInterval
    private let qos: DispatchQoS.QoSClass
    private var collectedAt = Date.distantPast
    /// 수집 대상 앱의 pid — 앱이 바뀌면 캐시를 버린다 (대상 앱이 따로 없는 모드는 nil)
    private var collectedKey: pid_t?
    private var isCollecting = false
    private var pendingQuery: Query?

    init(lifetime: TimeInterval, qos: DispatchQoS.QoSClass = .userInteractive) {
        self.lifetime = lifetime
        self.qos = qos
    }

    /// 캐시가 살아 있는지. key를 주면 같은 key로 모은 캐시일 때만.
    func isFresh(key: pid_t? = nil) -> Bool {
        key == collectedKey && Date().timeIntervalSince(collectedAt) < lifetime
    }

    /// 새로 모은다. 이미 모으는 중이면 query만 바꿔 둔다.
    /// prepare는 새 수집을 시작할 때만 메인 스레드에서 불리고, 돌려준 작업이 백그라운드에서 돈다.
    func refresh(for query: Query, key: pid_t? = nil,
                 prepare: () -> () -> [Item],
                 completion: @escaping (Query) -> Void) {
        pendingQuery = query
        guard !isCollecting else { return }
        isCollecting = true
        let work = prepare()
        DispatchQueue.global(qos: qos).async { [weak self] in
            let items = work()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isCollecting = false
                self.items = items
                self.collectedKey = key
                self.collectedAt = Date()
                if let pending = self.pendingQuery {
                    self.pendingQuery = nil
                    completion(pending)
                }
            }
        }
    }

    /// 백그라운드에서 collect로 새로 모은다 — 메인에서 준비할 것이 없는 경우
    func refresh(for query: Query, key: pid_t? = nil,
                 collect: @escaping () -> [Item],
                 completion: @escaping (Query) -> Void) {
        refresh(for: query, key: key, prepare: { collect }, completion: completion)
    }
}
