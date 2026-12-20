import Darwin
import Foundation

/// 앱을 새 버전으로 바꿔 넣기 전부터 떠 있던 위젯 확장 프로세스를 찾아 끈다.
///
/// 위젯 확장은 시스템(chronod)이 띄우고, 앱을 바꿔 넣어도(`brew upgrade` 등) 떠 있던 프로세스는 그대로 남는다.
/// 그러면 시스템이 그 프로세스가 만든 타임라인을 "Bundle version did not match"로 모두 버려서, 위젯이 마지막으로
/// 그린 모습에서 멈춘다(0.3.13으로 올린 뒤 이틀 동안 그랬다). 끄면 다음 갱신 때 시스템이 새 번들에서 다시 띄운다.
/// `scripts/install.sh`가 설치할 때 하는 일(`pkill -x SpotWidget`)을, 다른 길로 업데이트한 경우에도 하는 것이다.
enum StaleWidgetProcess {
    private static let processName = "SpotWidget"

    /// 지금 번들의 위젯 실행 파일로 뜬 것이 확실한 프로세스만 남기고 끈다.
    /// - Returns: 끈 프로세스 수.
    static func terminateAll() -> Int {
        guard let appex = Bundle.main.builtInPlugInsURL?.appendingPathComponent("\(processName).appex") else { return 0 }
        // 시스템이 알려 주는 프로세스 경로와 견주려면 심볼릭 링크를 다 푼 경로여야 한다
        // (`URL.resolvingSymlinksInPath`는 `/private`을 떼어 내 어긋난다).
        guard let resolved = realpath(appex.appendingPathComponent("Contents/MacOS/\(processName)").path, nil) else { return 0 }
        defer { free(resolved) }
        let executable = String(cString: resolved)
        guard let installedAt = changeDate(executable) else { return 0 }
        // 실행 파일은 그대로 두고 버전(Info.plist)만 바뀐 경우도 본다.
        let current = max(installedAt, changeDate(appex.appendingPathComponent("Contents/Info.plist").path) ?? 0)

        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return 0 }

        var terminated = 0
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        for pid in pids.prefix(count) where pid > 0 {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == getuid(), name(of: info) == processName else { continue }
            // 바꿔 넣기 전의 실행 파일은 옮겨졌거나 지워져서, 경로가 다르게 나오거나 아예 나오지 않는다.
            // 같은 자리에 덮어쓴 경우는 경로가 같으므로 뜬 시각으로 가린다.
            let isCurrent = path(of: pid) == executable && time_t(info.pbi_start_tvsec) >= current
            if !isCurrent, kill(pid, SIGKILL) == 0 { terminated += 1 }
        }
        return terminated
    }

    /// 파일을 그 자리에 써 넣은 때(상태 변경 시각). 압축에서 풀려 나온 파일은 수정 시각이 빌드한 때라 쓸 수 없다.
    private static func changeDate(_ path: String) -> time_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_ctimespec.tv_sec
    }

    private static func name(of info: proc_bsdinfo) -> String {
        var name = info.pbi_name
        let capacity = MemoryLayout.size(ofValue: name)
        return withUnsafePointer(to: &name) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
        }
    }

    private static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
