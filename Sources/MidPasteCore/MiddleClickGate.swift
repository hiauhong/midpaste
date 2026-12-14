import Foundation

/// 中键按下那一刻的完整判定：把「缓冲区有没有内容 / 缓存的事实 / 现在几点」
/// 合成两种结果之一。
///
/// - `.paste`：接管这一下，把缓冲区贴到焦点元素；
/// - `.passThrough`：不接管，原样交给 app（开新标签页、关标签页、自动滚动）。
///
/// **没有「吞掉但不贴」这个中间态**（2026-10-30 移除）。浏览器里落在链接 / 封面上的
/// 中键，门禁判完不接管就放行——那一下是用户想开新标签页，不是想让我们把它吃掉。
///
/// 抽成纯逻辑的理由很实际：这段判断跑在**事件 tap 回调**里（必须同步、极快、
/// 不能发 AX 查询），而它依赖的 AX 事实是提前缓存的。缓存过期怎么办、从没刷新过
/// 怎么办——这些分支在真机上很难穷举，但它们是「中键没反应」这类故障的高发区，
/// 所以值得脱离平台测掉。
public enum MiddleClickGate {
    /// 缓存的「光标下是什么 / 焦点可编辑吗」。左键按下和抬起时刷新。
    public struct Facts: Equatable, Sendable {
        /// 光标命中处**从最深层往上**的角色链。
        ///
        /// 存一整条链而不是一个角色：Chrome 书签最深那层报 `AXGroup`，
        /// 真正要用中键的按钮是它的祖先（见 `PasteDecision.shouldPaste(cursorRoles:)`）。
        public var cursorRoles: [String] = []

        /// 最深层那个角色，只看日志用。
        public var cursorRole: String? { cursorRoles.first }
        /// nil = AX 树说不清（终端 / 部分 IM 那种）
        public var editable: Bool?
        /// 光标是否落在**焦点元素的 frame** 里。
        ///
        /// nil = 不知道（焦点元素读不到、或它没有可读 frame）。为 false 时
        /// `PasteDecision` 会拒绝粘贴——「你指的不是你要贴的那个东西」。
        public var cursorOverFocusedElement: Bool?
        /// 采样时刻。**0 表示从未采过**——不是「很久以前」。
        public var at: TimeInterval
        /// 采样那一刻的前台 app，**只用于日志**，不参与判定。
        ///
        /// 记在事实里而不是中键回调里现查：回调只能碰内存，而 `NSWorkspace`
        /// 的前台查询同样是跨进程的一次调用。
        public var bundleID: String?

        /// 缓存有效期。超过就按「不知道」处理。
        ///
        /// 为什么可以过期：用户的操作序是「选中 → （点进目标 app）→ 中键」，
        /// 中间那一次左键点击会刷新缓存，所以中键读到的基本都是新鲜的。
        public static let ttl: TimeInterval = 2.0

        public init(
            cursorRoles: [String] = [],
            editable: Bool? = nil,
            cursorOverFocusedElement: Bool? = nil,
            bundleID: String? = nil,
            at: TimeInterval = 0
        ) {
            self.cursorRoles = cursorRoles
            self.editable = editable
            self.cursorOverFocusedElement = cursorOverFocusedElement
            self.bundleID = bundleID
            self.at = at
        }

        /// 只给一个角色的便利构造——链里只有一层时用。
        public init(
            cursorRole: String?,
            editable: Bool? = nil,
            bundleID: String? = nil,
            at: TimeInterval = 0
        ) {
            self.init(
                cursorRoles: cursorRole.map { [$0] } ?? [],
                editable: editable,
                bundleID: bundleID,
                at: at
            )
        }

        public func isFresh(now: TimeInterval) -> Bool {
            guard at > 0 else { return false }
            return now - at <= Self.ttl
        }
    }

    public enum Decision: Equatable, Sendable {
        case paste(text: String)
        case passThrough(Reason)

        public enum Reason: String, Equatable, Sendable {
            /// 缓冲区里什么都没有——中键与我们无关，原样放行。
            case emptyBuffer
            /// 门禁判定不该接管（光标在链接 / 按钮上等）。
            ///
            /// 浏览器里落在链接 / 封面上的中键也走这一支：不贴，但**放行**给浏览器
            /// 开新标签页。
            case gateDeclined
        }
    }

    /// 判定一次中键。
    ///
    /// 顺序：
    ///
    /// 1. **缓冲区为空 → 放行。** 没东西可贴时中键是纯浏览动作，装上 MidPaste
    ///    不该让「点链接开新标签页」失灵。
    /// 2. **缓存过期 / 从未采样 → 全部当「不知道」。** `PasteDecision` 对「不知道」
    ///    的答案是尝试粘贴——宁可多贴一次，也不要中键看起来坏了。
    /// 3. 用新鲜的事实走 `PasteDecision`。它说接管就接管；说不接管就**原样放行**，
    ///    让浏览器 / 其它 app 自己处理这一下（开新标签页、关标签页、自动滚动）。
    public static func decide(
        latest: String?,
        facts: Facts,
        now: TimeInterval
    ) -> Decision {
        guard let text = latest, !text.isEmpty else {
            return .passThrough(.emptyBuffer)
        }

        let observed = facts.isFresh(now: now) ? facts : Facts()

        let overtake = PasteDecision.shouldPaste(
            cursorRoles: observed.cursorRoles,
            cursorOverFocusedElement: observed.cursorOverFocusedElement,
            focusedEditable: { observed.editable }
        )
        return overtake ? .paste(text: text) : .passThrough(.gateDeclined)
    }
}
