import Foundation

/// 异步执行子进程并等待退出。
///
/// 不要用 `Process.waitUntilExit()`：它是同步阻塞调用，
/// 放在 actor 方法里会占住协作线程、把并发任务串行化；
/// 放在主线程（SwiftUI 按钮的 `Task {}` 继承 MainActor）里会直接卡住界面。
/// 这里用 `terminationHandler` + continuation 等退出，stderr 在进程运行期间异步读完。
enum ProcessRunner {
    struct Result {
        let status: Int32
        let stderr: String
    }

    static func run(_ proc: Process) async throws -> Result {
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        proc.standardOutput = FileHandle.nullDevice

        // 必须在进程运行期间异步读 stderr，否则输出超过管道缓冲区时子进程会阻塞在 write 上
        let stderrRead = Task.detached(priority: .utility) { () -> String in
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self)
        }

        let status: Int32 = try await withCheckedThrowingContinuation { cont in
            proc.terminationHandler = { process in
                cont.resume(returning: process.terminationStatus)
            }
            do {
                try proc.run()
                // 父进程持有的写端必须关掉，否则 readDataToEndOfFile 等不到 EOF
                stderrPipe.fileHandleForWriting.closeFile()
            } catch {
                stderrPipe.fileHandleForWriting.closeFile()
                cont.resume(throwing: error)
            }
        }

        let stderrText = await stderrRead.value
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Result(status: status, stderr: stderrText)
    }
}
