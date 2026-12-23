import Darwin
import Foundation
import OSLog

/// 앱을 새 버전으로 바꿔 넣기 전부터 떠 있던 위젯 확장 프로세스를 찾아 끈다.
///
/// 위젯 확장은 시스템(chronod)이 띄우고, 앱을 바꿔 넣어도(`brew upgrade` 등) 떠 있던 프로세스는 그대로 남는다.
/// 남은 프로세스는 예전 코드로 계속 그리고, 빌드 번호(`CFBundleVersion`)까지 달라졌으면 시스템이 그 프로세스가 만든
/// 타임라인을 "Bundle version did not match"로 모두 버려서 위젯이 마지막으로 그린 모습에서 멈춘다.
/// 끄면 다음 갱신 때 시스템이 새 번들에서 다시 띄운다.
/// `scripts/install.sh`가 설치할 때 하는 일을, 다른 길로 업데이트한 경우에도 하는 것이다.
enum StaleWidgetProcess {
    private static let processName = "SpotWidget"
    /// 위젯 실행 파일이 번들 안에서 놓이는 자리. 다른 프로그램을 건드리지 않게, 경로가 이것으로 끝나는 프로세스만 본다.
    private static let executableSuffix = "/\(processName).appex/Contents/MacOS/\(processName)"
    private static let log = Logger(subsystem: "com.gowoobro.spot.nowplaying", category: "stale")

    /// 지금 번들에서 뜬 것이 확실한 위젯 프로세스만 남기고 끈다.
    /// - Returns: 끈 프로세스 수.
    static func terminateStale() -> Int {
        let bundle = Bundle.main.bundleURL
        guard let plugIns = Bundle.main.builtInPlugInsURL else { return 0 }
        let appex = plugIns.appendingPathComponent("\(processName).appex")
        let executableURL = appex.appendingPathComponent("Contents/MacOS/\(processName)")
        // 시스템이 알려 주는 프로세스 경로와 견주려면 심볼릭 링크를 다 푼 경로여야 한다
        // (`URL.resolvingSymlinksInPath`는 `/private`을 떼어 내 어긋난다).
        guard let resolved = realpath(executableURL.path, nil) else {
            // 위젯을 뺀 빌드(ad-hoc 서명)에는 실행 파일이 없다.
            if errno != ENOENT { log.error("위젯 실행 파일 경로를 풀지 못함: errno \(errno)") }
            return 0
        }
        defer { free(resolved) }
        let executable = String(cString: resolved)

        // 번들을 지금 자리에 넣은 때. 이보다 먼저 뜬 프로세스는 바꿔 넣기 전의 것이다.
        // - 실행 파일·Info.plist: 그 자리에 덮어쓴 경우(Info.plist는 버전만 바뀐 경우).
        // - 번들에서 실행 파일까지의 폴더: 미리 풀어 둔 번들을 통째로 옮겨 넣은 경우. 옮기기는 안쪽 파일의
        //   시각을 바꾸지 않고, 지운 자리에 새 파일이 놓이면 예전 프로세스의 경로도 새 파일과 같게 나온다.
        var watched = [executable, appex.appendingPathComponent("Contents/Info.plist").path]
        var folder = executableURL.deletingLastPathComponent()
        while folder.path.hasPrefix(bundle.path) {
            watched.append(folder.path)
            if folder.path == bundle.path { break }
            folder = folder.deletingLastPathComponent()
        }
        guard let installedAt = watched.compactMap(changeTime).max() else {
            log.error("위젯 번들의 시각을 읽지 못함")
            return 0
        }

        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 256)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        guard count > 0 else {
            log.error("프로세스 목록을 읽지 못함: errno \(errno)")
            return 0
        }

        var terminated = 0
        // pid 0 이하에 신호를 보내면 프로세스 그룹 전체로 간다. 반드시 걸러 낸다.
        for pid in pids.prefix(count) where pid > 0 {
            // 시스템이 띄운 위젯 확장만 본다(부모가 launchd). 디버거로 띄운 것은 건드리지 않는다.
            guard let info = bsdInfo(of: pid), info.pbi_uid == getuid(), info.pbi_ppid == 1,
                  name(of: info) == processName else { continue }
            let startedAt = TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
            let path = path(of: pid)
            let reason: String
            if let path, !path.hasSuffix(executableSuffix) {
                continue  // 이름만 같은 다른 프로그램
            } else if path == nil {
                reason = "실행 파일이 지워짐"
            } else if path != executable {
                reason = "다른 자리의 번들에서 뜸"
            } else if startedAt < installedAt {
                reason = "번들을 넣기 전에 뜸"
            } else {
                continue  // 지금 번들에서 뜬 것
            }
            // 확인하는 사이 pid가 다른 프로세스로 넘어갔으면 그만둔다.
            guard let again = bsdInfo(of: pid), again.pbi_start_tvsec == info.pbi_start_tvsec,
                  again.pbi_start_tvusec == info.pbi_start_tvusec else { continue }
            // 위젯 확장은 잃을 상태가 없고, 바로 내려가야 뒤따르는 갱신이 새 프로세스로 간다.
            if kill(pid, SIGKILL) == 0 {
                terminated += 1
                log.info("오래된 위젯 프로세스 \(pid)를 끔: \(reason, privacy: .public) (뜬 때 \(Int(startedAt)), 번들 \(Int(installedAt)), 경로 \(path ?? "-", privacy: .public))")
            } else {
                log.error("오래된 위젯 프로세스 \(pid)를 끄지 못함: errno \(errno) (\(reason, privacy: .public))")
            }
        }
        return terminated
    }

    /// 파일을 그 자리에 써 넣은 때(상태 변경 시각). 압축에서 풀려 나온 파일은 수정 시각이 빌드한 때라 쓸 수 없다.
    private static func changeTime(_ path: String) -> TimeInterval? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return TimeInterval(info.st_ctimespec.tv_sec) + TimeInterval(info.st_ctimespec.tv_nsec) / 1_000_000_000
    }

    private static func bsdInfo(of pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private static func name(of info: proc_bsdinfo) -> String {
        var name = info.pbi_name
        let capacity = MemoryLayout.size(ofValue: name)
        return withUnsafeBytes(of: &name) { bytes in
            String(decoding: bytes.prefix(capacity).prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func path(of pid: pid_t) -> String? {
        // 시스템이 정한 경로 버퍼 크기(PROC_PIDPATHINFO_MAXSIZE).
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
