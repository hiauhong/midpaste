import Foundation

/// 单实例锁文件里记的那几行。
///
/// ## 为什么单独抽到 Core
///
/// 这是**纯格式**：渲染成文本、从文本解析回来。不碰文件系统、不碰 `flock`，所以能被
/// 单元测试覆盖；而 `flock` 那一半是内核给的保证（进程一死锁就自动释放），不需要我们测。
/// 分工清楚，两边各自可验证。
///
/// ## 它只是给人看的
///
/// 内容 = 「谁在跑、什么模式、什么时候起的」。**判断有没有别的实例，判据永远是
/// `flock` 本身**，不是这个文件。所以解析规则是「认不出来就当不知道」——
/// 读到半截内容、读到上个版本留下的字段、读到乱码，都只该少几个字段，绝不改变行为。
///
/// 这也意味着它不含任何用户数据：**没有任何一个字符来自你的选区**。落盘的元数据
/// 和 `ax-profiles.json` 是同一类东西，缓冲区仍然只在内存里、退出即清。
public struct InstanceLockRecord: Equatable {
    public var pid: Int32?
    public var mode: String?
    public var started: Date?

    public init(pid: Int32? = nil, mode: String? = nil, started: Date? = nil) {
        self.pid = pid
        self.mode = mode
        self.started = started
    }

    /// 值里**不许有换行**。一个含 `\n` 的模式名能在文件里凭空多出第二行
    /// （比如把自己伪装成 `pid=1`），所以渲染前先把换行压成空格。
    private static func oneLine(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    /// 写成 `键=值` 行。缺的字段直接不写行——不写 `pid=` 这种空值，
    /// 因为「字段不存在」和「字段是空串」对读的一侧是两件事。
    public func rendered() -> String {
        var lines: [String] = []
        if let pid { lines.append("pid=\(pid)") }
        if let mode { lines.append("mode=\(Self.oneLine(mode))") }
        if let started { lines.append("started=\(Self.formatter.string(from: started))") }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 宽容解析：认不出的键忽略、缺的字段留 nil、两侧空白剥掉、值里的 `=` 保留。
    /// **不抛错**——另一个进程正在写的时候读到半截是正常的，那只该表现成字段少几个。
    public static func parse(_ text: String) -> InstanceLockRecord {
        var record = InstanceLockRecord()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // 只按**第一个** `=` 切：模式名里万一有 `=` 也不该把它截断。
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "pid":
                record.pid = Int32(value)
            case "mode":
                record.mode = value.isEmpty ? nil : value
            case "started":
                record.started = formatter.date(from: value)
            default:
                break   // 未来版本加的字段，旧版本读到就当没看见
            }
        }
        return record
    }

    /// ISO8601（UTC）：人直接看锁文件时读得懂，而且和本地时区/语言无关。
    static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}
