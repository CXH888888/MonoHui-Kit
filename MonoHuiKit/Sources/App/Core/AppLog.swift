import Foundation
import Observation
import AppKit

/// 应用内日志：内存缓冲 + 文件持久化。
/// - 内存：最近 100 条，设置页实时显示
/// - 文件：~/.monohui-kit/logs/app.log，启动时载入历史，每条日志追加写入
/// 文件大小超过 3MB 时自动滚动重写（保留后半部分）
@Observable
final class AppLog {
    static let shared = AppLog()

    struct Entry: Identifiable, Hashable {
        let id = UUID()
        let timestamp: Date
        let category: String
        let level: Level
        let message: String

        enum Level: String, Hashable {
            case info = "ℹ️"
            case success = "✅"
            case warn = "⚠️"
            case error = "❌"
            case hot = "🔥"
        }
    }

    private(set) var entries: [Entry] = []
    private let maxEntries = 100
    private let lock = NSLock()
    /// 受 lock 保护的真实缓冲。并发压缩时多个任务同时写日志，
    /// 直接读写 entries（@Observable 属性）会与主线程刷新产生数据竞争。
    private var storage: [Entry] = []
    private let fileQueue = DispatchQueue(label: "com.monohui.kit.applog.file")
    private let logFileURL: URL
    private let maxFileSize: Int = 3_000_000 // 3MB
    /// 文件写入句柄：常开，避免每条日志都 open/close
    private var fileHandle: FileHandle?
    /// 距上次大小检查写了多少条
    private var writesSinceSizeCheck = 0
    /// 是否已经排了一次主线程刷新（合并批量日志）
    private var pendingUIUpdate = false

    /// 日志行时间戳格式化器：DateFormatter 构造很贵，全进程共用一个（只在 fileQueue 上用）
    private static let lineFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private init() {
        let logDir = FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent(".monohui-kit/logs")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        self.logFileURL = logDir.appendingPathComponent("app.log")

        loadHistoryFromFile()

        // 历史日志可能因为旧版本的坏字节一直没轮转（实测 9MB+）。启动时在后台收一次，
        // 不占主线程；之后写入路径仍按每 200 条检查一次大小。
        fileQueue.async { [weak self] in
            guard let self else { return }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: self.logFileURL.path),
               let size = (attrs[.size] as? NSNumber)?.intValue,
               size > self.maxFileSize {
                self.rotateLogFile()
            }
        }
    }

    /// 启动时只读日志尾部（最近 256KB）加载最近 100 条。
    ///
    /// 之前把整个文件读进来逐行解析（9MB / 9 万行，每行 DateFormatter + UUID），
    /// 且遇到历史遗留的坏字节 `String(data:encoding:.utf8)` 直接返回 nil——历史永远加载不出来。
    private func loadHistoryFromFile() {
        guard let handle = try? FileHandle(forReadingFrom: logFileURL) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 0 else { return }

        let maxBytes: UInt64 = 256 * 1024
        let start = size > maxBytes ? size - maxBytes : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return }

        var text = String(decoding: data, as: UTF8.self)
        if start > 0, let nl = text.firstIndex(of: "\n") {
            // 从中间截断时首行大概率是残行，丢掉
            text = String(text[text.index(after: nl)...])
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        var loaded: [Entry] = []
        loaded.reserveCapacity(maxEntries)
        for line in lines.reversed() {
            if let entry = parseLine(String(line), formatter: formatter) {
                loaded.append(entry)
                if loaded.count >= maxEntries { break }
            }
        }
        loaded.reverse()
        self.storage = loaded
        self.entries = loaded
    }

    private func parseLine(_ line: String, formatter: DateFormatter) -> Entry? {
        // 格式：[2026-07-14 09:26:21.656] [HotKey] ✅ 已注册 ...
        var rest = line
        guard rest.hasPrefix("[") else { return nil }
        rest.removeFirst()
        guard let endBracket = rest.firstIndex(of: "]") else { return nil }
        let timestampStr = String(rest[..<endBracket])
        rest = String(rest[rest.index(after: endBracket)...])

        guard rest.hasPrefix(" [") else { return nil }
        rest.removeFirst(2)
        guard let catEnd = rest.firstIndex(of: "]") else { return nil }
        let category = String(rest[..<catEnd])
        rest = String(rest[rest.index(after: catEnd)...])

        // rest 现在形如 " ✅ 已注册 ..."
        rest = rest.trimmingCharacters(in: .whitespaces)
        guard let firstChar = rest.first else { return nil }
        let level: Entry.Level
        switch firstChar {
        case "ℹ️".first: level = .info
        case "✅".first: level = .success
        case "⚠️".first: level = .warn
        case "❌".first: level = .error
        case "🔥".first: level = .hot
        default: level = .info
        }
        // 去掉 level emoji 和后面的空格
        var message = rest
        if let spaceIdx = message.firstIndex(of: " ") {
            message = String(message[message.index(after: spaceIdx)...])
        } else {
            message = ""
        }

        guard let ts = formatter.date(from: timestampStr) else { return nil }
        return Entry(timestamp: ts, category: category, level: level, message: message)
    }

    func log(_ message: String, category: String = "App", level: Entry.Level = .info) {
        let entry = Entry(timestamp: Date(), category: category, level: level, message: message)
        lock.lock()
        storage.append(entry)
        if storage.count > maxEntries {
            storage.removeFirst(storage.count - maxEntries)
        }
        // 合并刷新：一次批量压缩会连续写几百条，逐条 dispatch 到主线程毫无必要
        let shouldScheduleUI = !pendingUIUpdate
        pendingUIUpdate = true
        lock.unlock()

        if shouldScheduleUI {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.entries = self.storage
                self.pendingUIUpdate = false
                self.lock.unlock()
            }
        }
        appendToFile(entry: entry)
    }

    private func appendToFile(entry: Entry) {
        // 串行队列保证多线程批量压缩时不会交错写入同一文件
        fileQueue.async { [weak self] in
            self?.writeToFile(entry: entry)
        }
    }

    /// 写文件：复用同一个 FileHandle，避免每条日志都 open/close 三次系统调用；
    /// DateFormatter 也缓存——之前每条日志 new 一个，批量压缩时是实打实的开销。
    private func writeToFile(entry: Entry) {
        let line = "[\(Self.lineFormatter.string(from: entry.timestamp))] [\(entry.category)] \(entry.level.rawValue) \(entry.message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if fileHandle == nil {
            // 必须用 O_APPEND 打开：服务菜单子进程和主进程会同时写同一个日志文件，
            // 各自 seekToEnd 记下的偏移在对方写入后就过期了，继续按旧偏移写会覆盖别人的日志行，
            // 甚至把多字节字符拦腰截断（历史日志里的坏字节就是这么来的）。
            // O_APPEND 由内核保证每次 write 都追加到当前文件末尾。
            let fd = open(logFileURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
            if fd >= 0 {
                fileHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
        }
        try? fileHandle?.write(contentsOf: data)

        // 大小检查很便宜但没必要每条都做，攒够 200 条查一次
        writesSinceSizeCheck += 1
        if writesSinceSizeCheck >= 200 {
            writesSinceSizeCheck = 0
            if let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
               let size = attrs[.size] as? Int, size > maxFileSize {
                rotateLogFile()
            }
        }
    }

    /// 滚动日志：保留后半部分，前半部分丢弃。
    ///
    /// 按字节切分、不做严格 UTF-8 解码：日志里一旦出现坏字节（历史版本写入中断会留下），
    /// `String(data:encoding:.utf8)` 会返回 nil，导致轮转永远失败、文件无限增长。
    private func rotateLogFile() {
        try? fileHandle?.close()
        fileHandle = nil
        guard let data = try? Data(contentsOf: logFileURL), data.count > maxFileSize / 2 else { return }
        let half = data.count / 2
        let tail = data[half...]
        // 从后半段的第一个换行之后开始保留，避免留下半行
        let kept: Data
        if let nl = tail.firstIndex(of: 0x0A) {
            kept = Data(tail[tail.index(after: nl)...])
        } else {
            kept = Data(tail)
        }
        try? kept.write(to: logFileURL)
        writesSinceSizeCheck = 0
    }

    func clear() {
        lock.lock()
        storage = []
        lock.unlock()
        entries = []
        // 文件操作必须回到 fileQueue：否则会与正在进行的写入抢同一个文件 / FileHandle 偏移
        fileQueue.async { [weak self] in
            guard let self else { return }
            try? self.fileHandle?.close()
            self.fileHandle = nil
            self.writesSinceSizeCheck = 0
            try? Data().write(to: self.logFileURL)
        }
    }

    func exportText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return entries.reversed().map { e in
            "[\(formatter.string(from: e.timestamp))] [\(e.category)] \(e.level.rawValue) \(e.message)"
        }.joined(separator: "\n")
    }

    func copyToPasteboard() {
        let text = exportText()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
