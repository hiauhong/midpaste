import Foundation

/// 把文本切成「一次键盘事件能带走的块」。
///
/// 为什么需要它：textsync 的 `typeTextByKeyboardEvents`（`ContentView.swift:881`）
/// 是**逐 scalar** 发一对 keyDown/keyUp，而且每个字符 `usleep(1000)`。
/// 它传的是密码、链接、验证码——几十个字符，无感。但 MidPaste 的典型场景是
/// 「选一大段话再中键粘贴」：**1000 字符 = 1 秒多的打字机效果**，不能接受。
///
/// 本类型只做纯计算，不碰 CoreGraphics，所以能脱离权限跑测试。
public enum UnicodeChunker {
    /// 单个键盘事件可携带的 UTF-16 单元上限。
    ///
    /// **M0 实测（macOS 27.0 / arm64，`midpaste-probe delivery`）**：
    ///   · 事件里**存得下** 8192+ 单元，量程内没探到截断点
    ///   · 直派给真实 `NSTextView` 时 **16384 字符单事件完整到达，内容逐字一致，约 4ms**
    ///
    /// 那为什么不直接把上限设成 16384：实测走的是**直派**路径（CGEvent → NSEvent
    /// → `keyDown`），**绕过了 window server**。窗口投递那一层还没量（`delivery
    /// --focused` 需要非锁屏会话）。在那一层验证之前，256 是个有据可依的保守值：
    /// 比逐 scalar 少 200 倍事件数，同时给投递层留足余量。
    ///
    /// 另注：textsync 的逐 scalar + `usleep(1000)` 写法在它自己的场景（密码、验证码、
    /// 链接）没问题，但 MidPaste 的典型场景是「选一大段话再中键粘贴」——1100 字符
    /// 就是 1.1 秒的打字机效果，不能接受。
    public static let assumedLimit = 256

    public static func chunks(_ text: String, limit: Int = assumedLimit) -> [[UInt16]] {
        chunks(utf16: Array(text.utf16), limit: limit)
    }

    /// 按 `limit` 个 UTF-16 单元切块，**绝不在代理对中间切开**。
    ///
    /// 切在代理对中间会把一个 emoji（或任何非 BMP 字符）劈成两个非法
    /// UTF-16 单元，上屏后变成 `\uFFFD` 或乱码。
    ///
    /// 这是原语而不是 `String` 版本：上屏路径本来就是按 UTF-16 单元工作的
    /// （`CGEventKeyboardSetUnicodeString` 收的就是单元数组），而且像
    /// 「孤立的低位代理」这种病态输入在 Swift `String` 里根本无法表示——
    /// 只有在这一层才测得到。
    public static func chunks(utf16 units: [UInt16], limit: Int = assumedLimit) -> [[UInt16]] {
        precondition(limit >= 2, "limit 至少为 2，否则放不下代理对")
        guard !units.isEmpty else { return [] }

        var out: [[UInt16]] = []
        var i = 0
        while i < units.count {
            var end = min(i + limit, units.count)
            // 块尾正好把高位代理切下来 → 退一格，让它和低位代理同块
            if end < units.count, isHighSurrogate(units[end - 1]) {
                end -= 1
            }
            // 病态输入（字符串本身从低位代理开始）兜底：不能切出空块
            if end <= i { end = min(i + limit, units.count) }
            out.append(Array(units[i..<end]))
            i = end
        }
        return out
    }

    /// 块数——用来估「这次粘贴要发多少个事件」。
    public static func eventCount(for text: String, limit: Int = assumedLimit) -> Int {
        chunks(text, limit: limit).count
    }

    /// 估算耗时（秒）。`delayPerEvent` 是每块之间的固定间隔；纯发送是很快的，
    /// 慢的是为了保证目标 app 的输入上下文跟得上而留的间隔。
    public static func estimatedSeconds(
        for text: String,
        limit: Int = assumedLimit,
        delayPerEvent: TimeInterval = 0
    ) -> TimeInterval {
        Double(eventCount(for: text, limit: limit)) * delayPerEvent
    }

    public static func isHighSurrogate(_ u: UInt16) -> Bool { (0xD800...0xDBFF).contains(u) }
    public static func isLowSurrogate(_ u: UInt16) -> Bool { (0xDC00...0xDFFF).contains(u) }
}
