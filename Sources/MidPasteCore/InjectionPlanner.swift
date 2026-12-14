import Foundation

/// 一次中键该按什么顺序上屏，或者干脆拒绝。
///
/// 这是**策略**，所以放 Core：它不碰任何平台 API，纯靠几个事实就能判，也就
/// 能脱离权限和 GUI 测试。
public enum InjectionPlanner {
    public enum RefusalReason: String, Equatable, Sendable {
        /// 焦点明确落在不可编辑的控件上——点了按钮/链接/列表。
        case focusIsNotEditable
    }

    public enum Plan: Equatable, Sendable {
        case refuse(RefusalReason)
        /// 按顺序尝试，成功即停。
        case attempt([InjectionChannel])
    }

    /// 固定顺序：**键盘事件为主，AX 直写为备**。
    ///
    /// 别把它反过来。AX 直写看起来更干净（不合成按键、不碰剪贴板、不受 Secure
    /// Input 影响），但 textsync 的实测是：**不少 app 会「假装接受」——返回
    /// `.success` 却没插进去**。所以它只能当备用。
    public static let channelOrder: [InjectionChannel] = [.keyboardEvents, .accessibility]

    /// 决定这次该怎么上屏。
    ///
    /// 三条规则，每条都有来源：
    ///
    /// - 焦点**明确不是**可编辑控件 → 拒绝。保护「中键点在链接/按钮/标签页上」
    ///   的情况，否则会往奇怪的地方塞字。
    /// - 「**说不清**」（`editable == nil`，AX 树贫瘠的 kitty / 微信）→ **仍然尝试**。
    ///    故意的点击应该赢：拒绝才是让中键看起来坏掉的原因，而 X11 就是往指针处贴。
    /// - **拿不到焦点元素** → 只走键盘事件。AX 直写没有目标元素可写；但键盘事件
    ///    仍能上屏——「拿不到焦点就整个不动」会让功能在那些 app 里直接不可用。
    public static func plan(focusFound: Bool, editable: Bool?) -> Plan {
        guard focusFound else { return .attempt([.keyboardEvents]) }
        if editable == false { return .refuse(.focusIsNotEditable) }
        return .attempt(channelOrder)
    }

    /// 一次尝试的最终结论。`attempts` 按 `channelOrder` 顺序记每一步的结果。
    public static func finalize(_ attempts: [(InjectionChannel, StepResult)]) -> InjectionOutcome {
        // `unverifiable` 也算成功：控件不暴露 AXValue 时只能采信 API 返回值。
        // 把它当失败会变成「明明贴上去了却报失败」，而且后面没有第三级可退。
        // （这一条必须和 `AXWriteVerdict.isSuccess` 保持一致。）
        if let (channel, _) = attempts.first(where: { $0.1.isSuccess }) {
            return .done(channel)
        }
        let detail = attempts
            .map { "\($0.0.rawValue):\($0.1.label)" }
            .joined(separator: " → ")
        return .failed(reason: detail.isEmpty ? "没有任何可用通道" : detail)
    }

    /// 单级尝试的结果。
    public enum StepResult: Equatable, Sendable {
        case succeeded
        case failed
        /// AX 层专用：控件不暴露 AXValue，只能采信 API 返回值。
        case unverifiable

        public var isSuccess: Bool {
            self == .succeeded || self == .unverifiable
        }

        public var label: String {
            switch self {
            case .succeeded: return "ok"
            case .failed: return "fail"
            case .unverifiable: return "unverifiable"
            }
        }
    }

    /// AX 层的判读 → 单级结果。
    public static func stepResult(for verdict: AXWriteVerdict) -> StepResult {
        switch verdict {
        case .applied: return .succeeded
        case .unverifiable: return .unverifiable
        case .notSettable, .apiFailed, .fakeSuccess: return .failed
        }
    }
}
