import Foundation

/// 第二缓冲区。随选随换，最近一次永远在 `latest`。
///
/// 契约（沿用 X11 PRIMARY 的语义）：
///
/// - **last wins**：新内容无条件顶掉旧的，不做「这次看着像误选，忽略」。
///   X11 就是无脑覆盖，用户反而不需要思考。
/// - **空选区不更新**：见 `SelectionEntry.isUsable`。
/// - **同内容只算「已刷新」**：拖选和双击过程中同一段内容会被反复报回，
///   每次都插一条历史会让历史刷屏。返回 `.refreshed` 也让调用方知道
///   「捕获发生了但没变化」——pill 不该为它再闪一次。
/// - **永不读写系统 CLIPBOARD**。本类型不 import AppKit，物理上做不到，
///   这是刻意的：契约靠类型系统守，不靠自觉。
public struct SelectionBuffer {
    public private(set) var latest: SelectionEntry?

    /// 新的在前。
    public private(set) var history: [SelectionEntry]

    public let capacity: Int

    public enum OfferOutcome: Equatable {
        /// 空/纯空白，被拒绝——缓冲保持原样。
        case ignoredEmpty
        /// 与当前 latest 同内容，无事发生。
        case refreshed
        /// 真的换了内容，已进历史。
        case appended
    }

    public init(capacity: Int = 20) {
        self.capacity = max(1, capacity)
        self.history = []
    }

    @discardableResult
    public mutating func offer(_ entry: SelectionEntry) -> OfferOutcome {
        guard entry.isUsable else { return .ignoredEmpty }

        if let latest, latest.text == entry.text {
            return .refreshed
        }

        latest = entry
        history.insert(entry, at: 0)
        if history.count > capacity {
            history.removeLast(history.count - capacity)
        }
        return .appended
    }

    /// 用户显式投放（热键 / CLI）。与自动捕获同一条路径，只改 kind。
    @discardableResult
    public mutating func offerManual(_ text: String) -> OfferOutcome {
        offer(SelectionEntry(text: text, kind: .manual))
    }

    public mutating func clear() {
        latest = nil
        history.removeAll()
    }

    /// 缓冲区是内存态的——**退出即清，永不落盘**。
    /// 这不是省事，是隐私上的必然选择：快照会活得比源程序久
    /// （X11 里源程序一退数据就没了，我们这里不会），所以绝不能留痕。
    public var isEmpty: Bool { latest == nil }
}
