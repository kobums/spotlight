import Foundation

/// 앱 데이터(JSON·클립보드 이미지)를 두는 ~/Library/Application Support/Spot.
enum AppSupport {
    /// Spot 폴더(또는 그 아래 subpath 폴더) — 없으면 만든다
    static func directory(_ subpath: String? = nil) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        var dir = base.appendingPathComponent("Spot", isDirectory: true)
        if let subpath { dir.appendPathComponent(subpath, isDirectory: true) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

extension UserDefaults {
    /// 저장된 적 없으면 defaultValue — bool(forKey:)는 그때 false라 "기본 켜짐" 설정에 못 쓴다
    func bool(forKey key: String, default defaultValue: Bool) -> Bool {
        object(forKey: key) as? Bool ?? defaultValue
    }
}

/// Application Support/Spot/<파일명>에 Codable 값을 JSON으로 저장하는 헬퍼.
/// 저장은 디바운스되어 마지막 호출 후 지연 시간이 지나면 한 번만 기록된다.
final class JSONFileStore<Value: Codable> {
    private let fileURL: URL
    private let saveDelay: TimeInterval
    private var saveWorkItem: DispatchWorkItem?

    init(filename: String, saveDelay: TimeInterval) {
        fileURL = AppSupport.directory().appendingPathComponent(filename)
        self.saveDelay = saveDelay
    }

    func load() -> Value? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    /// 현재 값의 스냅숏을 지연 저장. 연속 호출되면 마지막 스냅숏만 기록된다.
    func scheduleSave(_ value: Value) {
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [fileURL] in
            if let data = try? JSONEncoder().encode(value) {
                try? data.write(to: fileURL)
            }
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + saveDelay, execute: item)
    }
}
