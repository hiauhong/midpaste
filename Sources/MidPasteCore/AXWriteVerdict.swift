import Foundation

/// AX 直写 `kAXSelectedText` 的结果判读。
///
/// 这是 textsync 交出来的最贵的一条知识（`ContentView.swift:802`）：
///
/// > 主路径是键盘事件。辅助功能直接写 AXSelectedText 更干净，但**不少 App 会
/// > 「假装接受」——返回 .success 却没插进去**，而且读不回 AXValue 没法校验。
///
/// 所以：
/// 1. **键盘事件优先，AX 直写只做备用**——别因为「AX 更干净」就把它排前面。
/// 2. 三态必须分开，不能把 `success` 当成功。这就是「每一级失败都要可观测」
///    的落地：静默退化比直接失败难查得多。
public enum AXWriteVerdict: Equatable {
    /// 属性不可写——直接跳过这一级，别浪费一次 IPC。
    case notSettable
    /// 写了，且读回校验通过（AXValue 真的变了）。
    case applied
    /// 写了，返回 success，但控件不暴露 AXValue，**无从校验**——只能采信。
    case unverifiable
    /// 返回 success 但 AXValue 没变：假成功。**必须记为失败并回落到其它级。**
    case fakeSuccess
    /// API 直接报错。
    case apiFailed

    public var isSuccess: Bool {
        self == .applied || self == .unverifiable
    }

    /// 日志与 NDJSON 里的稳定标签。
    public var label: String {
        switch self {
        case .notSettable: return "notSettable"
        case .applied: return "applied"
        case .unverifiable: return "unverifiable"
        case .fakeSuccess: return "fakeSuccess"
        case .apiFailed: return "apiFailed"
        }
    }

    public static func judge(
        apiSucceeded: Bool,
        settable: Bool,
        before: String?,
        after: String?
    ) -> AXWriteVerdict {
        guard settable else { return .notSettable }
        guard apiSucceeded else { return .apiFailed }
        guard let before, let after else { return .unverifiable }
        return before == after ? .fakeSuccess : .applied
    }

    /// **原地写回测试**的判读（M0 探针专用）。
    ///
    /// 探针不能拿用户的文档做实验，所以它的写回测试是「把选中的文字原样写回去」
    /// ——内容不变。于是上面那个按 `AXValue` 判读的办法在这里失效了：内容本来就
    /// 没变，`fakeSuccess` 会误报一片。
    ///
    /// 真正的信号是**选区范围**：真的写进去会把选区替换掉（范围收缩或移动），
    /// 假成功则原样不动。这样既能量出「假成功」的真实比例，又不动用户一个字符。
    public static func judgeInPlaceWrite(
        apiSucceeded: Bool,
        settable: Bool,
        rangeBefore: SelectionRange?,
        rangeAfter: SelectionRange?
    ) -> AXWriteVerdict {
        guard settable else { return .notSettable }
        guard apiSucceeded else { return .apiFailed }
        guard let rangeBefore, let rangeAfter else { return .unverifiable }
        return rangeBefore == rangeAfter ? .fakeSuccess : .applied
    }
}

/// 纯值版本的选区范围——`Core` 不 import ApplicationServices，
/// 所以不直接用 `CFRange`。探针负责转换。
public struct SelectionRange: Equatable, Sendable {
    public var location: Int
    public var length: Int

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }
}

/// 一次上屏的结果。两级的顺序是固定的：① 键盘事件（主）② AX 直写（备）。
///
/// 刻意**没有 ⌘V 这一级**——那是临时占用剪贴板的最后手段，但它必须占用系统
/// 剪贴板并面对「恢复时冲掉用户刚复制的东西」的竞态。MidPaste 的契约是
/// 永不读写系统 CLIPBOARD，所以整级删掉，竞态这一类问题也就不存在了。
public enum InjectionChannel: String, Equatable, Sendable {
    case keyboardEvents = "keyboard"
    case accessibility = "ax"
}

public enum InjectionOutcome: Equatable, Sendable {
    case done(InjectionChannel)
    case noFocusElement(reason: String)
    case notEditable(role: String)
    case failed(reason: String)
}
