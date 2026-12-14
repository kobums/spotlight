import Foundation

/// 외부 명령 실행 공통 (hidutil·pmset·osascript·shortcuts·eden).
enum ProcessRunner {
    /// 띄우기만 하고 기다리지 않는다 (출력은 그대로 둔다)
    static func launch(_ path: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        try? process.run()
    }

    /// 끝날 때까지 기다린다. 성공(종료 코드 0)하면 stdout(captureOutput이 false면 빈 문자열),
    /// 실행 실패·0이 아닌 종료·시간 초과면 nil. stderr는 버린다.
    ///
    /// stdout은 끝나기 전에 읽는다 — 다 읽지 않고 기다리면 파이프가 찬 자식이 멈춰 영영 안 끝난다.
    /// captureOutput을 끄면 stdout도 버린다 — 자식(GUI 실행용 open 등)이 파이프를 물고 있으면
    /// EOF가 오지 않아 읽기가 끝나지 않을 수 있을 때 쓴다.
    @discardableResult
    static func run(_ executable: URL, _ arguments: [String],
                    captureOutput: Bool = true, timeout: TimeInterval? = nil) -> String? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = captureOutput ? pipe : FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch { return nil }
        let timeoutWork = timeout.map { seconds in
            let work = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: work)
            return work
        }
        let data = captureOutput ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
        process.waitUntilExit()
        timeoutWork?.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func run(_ path: String, _ arguments: [String],
                    captureOutput: Bool = true, timeout: TimeInterval? = nil) -> String? {
        run(URL(fileURLWithPath: path), arguments, captureOutput: captureOutput, timeout: timeout)
    }
}
