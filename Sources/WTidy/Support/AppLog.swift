import Foundation

/// 简单文件日志：写入 ~/Library/Logs/WTidy.log，超过 512KB 自动轮转。
/// 所有写操作走串行队列，线程安全。
final class AppLog {
    static let shared = AppLog()

    private let queue = DispatchQueue(label: "com.allblue.wtidy.log")
    private let maxBytes = 512 * 1024
    private var handle: FileHandle?
    private let url: URL

    private init() {
        url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/WTidy.log")
        openHandle()
    }

    static func info(_ message: String) { shared.write("INFO ", message) }
    static func warn(_ message: String) { shared.write("WARN ", message) }
    static func error(_ message: String) { shared.write("ERROR", message) }

    var logPath: URL { url }

    // MARK: - Private

    private func openHandle() {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        handle = FileHandle(forWritingAtPath: url.path)
        _ = try? handle?.seekToEnd()
    }

    /// 时间戳精确到毫秒：排查拖拽识别这类时序问题时，秒级看不出先后
    private let stampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private func write(_ level: String, _ message: String) {
        let date = Date()
        queue.async { [weak self] in
            guard let self = self else { return }
            let line = "\(self.stampFormatter.string(from: date)) [\(level)] \(message)\n"
            self.rotateIfNeeded()
            guard let data = line.data(using: .utf8) else { return }
            self.handle?.write(data)
        }
    }

    private func rotateIfNeeded() {
        // 大小必须用现构造的 URL 取：resourceValues 的结果会缓存在 URL 实例上，
        // 常量 url 第一次取过之后永远返回同一个值——曾导致第一次轮转后每写一行都误判超限，
        // 日志永远只剩最后一行，排查问题时无历史可查
        let size = (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        guard let size, size > maxBytes else { return }
        handle?.closeFile()
        let old = URL(fileURLWithPath: url.path + ".old")
        try? FileManager.default.removeItem(at: old)   // moveItem 不覆盖已存在的目标
        try? FileManager.default.moveItem(at: url, to: old)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = FileHandle(forWritingAtPath: url.path)
    }
}
