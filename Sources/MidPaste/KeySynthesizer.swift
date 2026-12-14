import CoreGraphics
import Foundation
import MidPasteCore

/// 上屏的第一级（主路径）：分块 Unicode 键盘事件。
///
/// 与 textsync 的 `typeTextByKeyboardEvents`（`ContentView.swift:881`）的两处关键差异：
///
/// 1. **分块而不是逐 scalar**，且去掉每字符 `usleep(1000)`。
///    M0 实测：1100 字符从「2200 个事件 + ≥1100ms 忙等」降到「9 个事件 + 几毫秒」。
/// 2. **不写死任何 keycode**：只发 Unicode 字符串、`virtualKey` 恒为 0。
///
/// 关于第 2 点值得说明：「按当前键盘布局取键码」那类修复只对合成**组合键**有意义；
/// MidPaste 根本不合 ⌘C/⌘V（那是被明确砍掉的一级），只发 Unicode 字符串，
/// 所以与键盘布局天然无关。
enum KeySynthesizer {
    /// 事件投递方式。
    ///
    /// 这是个**注入点**，不是可有可无的抽象：`midpaste selfcheck` 需要把同一批
    /// 事件喂给**自己进程内的**文本框，才能在锁屏 / 无前台焦点的情况下也验证
    /// 「分块送出的内容是不是逐字一致」。生产路径走的还是窗口系统。
    typealias Poster = (_ event: CGEvent, _ isKeyDown: Bool) -> Void

    static func postToHID(_ event: CGEvent, _ isKeyDown: Bool) {
        event.post(tap: .cghidEventTap)
    }

    /// 块间留一点间隔，给目标 app 的输入上下文喘口气。
    ///
    /// 代价可以忽略：按 256 单元/块算，1000 字符只有 4 块 → 3ms。而 textsync 那种
    /// 逐字符 sleep 是 1000ms。这点余量买的是「长文本不会被前端框架吞掉中间一段」。
    static let interChunkDelay: TimeInterval = 0.001

    /// 返回 false 只表示**事件构造失败**，不代表目标 app 收到了或没收到。
    /// 键盘事件这条路**没有回执**——这正是它旁边还留着一级 AX 直写
    /// （有读回校验）的原因，也是 `Paster` 在「已发送但没法确认」时必须
    /// **停下而不是回落到 AX** 的原因（否则会贴两份）。
    @discardableResult
    static func type(
        _ text: String,
        limit: Int = UnicodeChunker.assumedLimit,
        interChunkDelay: TimeInterval = KeySynthesizer.interChunkDelay,
        post: Poster = KeySynthesizer.postToHID
    ) -> Bool {
        guard !text.isEmpty else { return true }

        let source = CGEventSource(stateID: .combinedSessionState)
        let chunks = UnicodeChunker.chunks(text, limit: limit)

        for (index, chunk) in chunks.enumerated() {
            var units = chunk
            guard
                let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            else { return false }

            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            post(down, true)
            post(up, false)

            if index < chunks.count - 1, interChunkDelay > 0 {
                usleep(useconds_t(interChunkDelay * 1_000_000))
            }
        }
        return true
    }

    /// 这次上屏会发多少个事件——日志里用来解释「为什么这么大的文本几乎没延迟」。
    static func eventCount(for text: String, limit: Int = UnicodeChunker.assumedLimit) -> Int {
        UnicodeChunker.eventCount(for: text, limit: limit) * 2
    }
}
