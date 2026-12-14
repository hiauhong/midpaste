import Foundation

/// 「这次鼠标抬起，该不该去查一次选中？」
///
/// macOS 没有「当前选区归谁」这个可查询的状态——X11 有，就是 server 里那个
/// owner 指针，任何客户端随时 `XGetSelectionOwner` 就能问。macOS 只能靠听，
/// 所以必须自己挑一个触发时机。
///
/// 这里用**左键抬起**，而不是订阅 `kAXSelectedTextChangedNotification`：
/// 前者更可靠（不少 app 根本不发那个通知），也更省（不用给每个 app 挂
/// observer、不用轮询）。
///
/// 去抖窗口存在的唯一理由是「双击/三击会连发多次抬起」——**它是实现细节，
/// 不是产品概念**。用户能感觉到的延迟就是 bug，所以默认 200ms（无感），
/// 而不是「选中 n 秒才算复制」。
///
/// 注意是 **trailing** 去抖：每次抬起都把期限往后推。双击选词时第一次抬起
/// 抓到的是「词还没选中」的空选区，必须合并到第二次之后再查。
public struct CaptureGate {
    public var debounce: TimeInterval

    /// 已排定的查询时刻；nil 表示没有待办。
    private var deadline: TimeInterval?

    public init(debounce: TimeInterval = 0.2) {
        self.debounce = max(0, debounce)
    }

    public var hasPending: Bool { deadline != nil }

    /// 记一次鼠标抬起。返回**本次排定的查询时刻**，调用方据此定时。
    /// 后续的抬起会把这个时刻继续往后推。
    @discardableResult
    public mutating func mouseUp(at t: TimeInterval) -> TimeInterval {
        let d = t + debounce
        deadline = d
        return d
    }

    /// 到点了就返回 true 并清空待办。调用方用它决定是否真的发 AX 查询。
    public mutating func shouldFire(at t: TimeInterval) -> Bool {
        guard let deadline else { return false }
        guard t >= deadline else { return false }
        self.deadline = nil
        return true
    }

    /// 键盘产生的选区（⇧+方向键、⌘A）不经过鼠标抬起，直接放行。
    /// 采样时刻也记下来，免得紧接着的一次抬起又查一遍。
    @discardableResult
    public mutating func keyboardSelection(at t: TimeInterval) -> Bool {
        deadline = nil
        return true
    }

    public mutating func cancel() { deadline = nil }
}
