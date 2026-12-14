import Foundation

/// 诊断日志。
///
/// 这个进程没有窗口，出问题时用户看到的只有「中键没反应」。所以关键路径
/// （捕获、门禁判定、上屏结果、tap 死活）都要留痕，否则无从排查。
final class Log {
    static let shared = Log()

    private let lock = NSLock()
    private var recent: [String] = []
    private let capacity = 200

    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var verbose = false

    func log(_ message: String) {
        record(message, echo: true)
    }

    /// 只在 `--verbose` 时打屏，但始终进环形缓冲。
    func debug(_ message: String) {
        record(message, echo: verbose)
    }

    private func record(_ message: String, echo: Bool) {
        let line = "\(formatter.string(from: Date()))  \(message)"
        lock.lock()
        recent.append(line)
        if recent.count > capacity { recent.removeFirst(recent.count - capacity) }
        lock.unlock()

        if echo {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
    }

    func tail(_ count: Int = 30) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(recent.suffix(count))
    }
}
