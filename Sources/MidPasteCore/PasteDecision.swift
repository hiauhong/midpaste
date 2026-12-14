import Foundation

/// 中键（以及触控板等价手势）该不该由 MidPaste 接管。
///
/// 输入只有三样**已经缓存好的**事实（它跑在事件 tap 的回调路径上，这里不碰 AX）：
/// 光标命中处的角色链、焦点元素可写吗、光标是否落在焦点元素的 frame 里。
///
/// 判定按优先级从上往下走，第一条命中的说了算：
///
/// | 顺序 | 条件 | 结果 |
/// |---|---|---|
/// | 1 | 链上有文本控件 | 贴 |
/// | 2 | 链上有自己消费中键的角色 | 不贴 |
/// | 3 | 光标不在焦点元素上 | 不贴 |
/// | 4 | 焦点元素明确不可写 | 不贴 |
/// | 5 | 其余（含「说不清」） | 贴 |
///
/// 几条顺序上的讲究，每一条都是真机踩出来的：
///
/// - **文本控件排在「中键自用者」前面。** 命中的是最具体的那一层；反过来写的话，
///   祖先里随便一个链接就会把输入框里的粘贴否决掉。
/// - **角色链只用来否决，不用来批准。** web / Electron 在输入框上也报 `AXGroup`，
///   如果要求「必须看见文本控件才贴」，这些输入框会被全部误杀。
/// - **第 5 条兜住 AX 树贫瘠的 app。** 终端、部分 IM 什么角色都不报；对它们，
///   拒绝才是真正的故障（「中键没反应」）。
public enum PasteDecision {
    /// 能输入文字的角色。
    public static let textRoles: Set<String> = [
        "AXTextArea", "AXTextField", "AXSearchField", "AXComboBox",
    ]

    /// 自己消费中键的角色——粘贴绝不能抢走它们，否则浏览器手势
    /// （新标签打开链接、关闭标签页）和真实控件都会坏掉。
    public static let clickOwnedRoles: Set<String> = [
        "AXLink", "AXButton", "AXTab", "AXRadioButton", "AXCheckBox",
        "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXDisclosureTriangle",
        "AXSlider", "AXScrollBar", "AXIncrementor",
    ]

    /// 只有角色、没有别的信息时的快判：是不是文本控件。
    public static func shouldPaste(role: String?) -> Bool {
        guard let role else { return false }
        return textRoles.contains(role)
    }

    /// 完整判定：看**整条链**，不只看最深那一层。
    ///
    /// 为什么要看链（macOS 27.0 实测）：Chrome 书签命中最深那层报 `AXGroup`，
    /// 真正要用中键的按钮在祖先；bilibili 搜索结果页的封面，`AXLink` 在第 5 层。
    /// 只看最深一层的版本会把这些中键误当成粘贴，症状是「在书签上按中键开不了
    /// 新标签页」。
    ///
    /// 还有一条同样重要的规则（2026-10-15 加）：**光标得落在焦点元素的 frame 里**。
    /// 用户指着视频封面、焦点却在搜索框里（YouTube 那类，链接被 Chromium 从 AX 树
    /// 里剪掉了，爬多少层都看不见），贴进去就是把字送到他没在指的地方。
    ///
    /// `cursorOverFocusedElement == nil`（AX 树说不清、或焦点元素没有可读 frame）
    /// 时不做否决——同一套降级方向：不知道就别拦。
    public static func shouldPaste(
        cursorRoles: [String],
        cursorOverFocusedElement: Bool? = nil,
        focusedEditable: () -> Bool?
    ) -> Bool {
        switch chainClaim(cursorRoles) {
        case .textInput:
            return true
        case .clickOwner:
            return false
        case nil:
            break
        }

        // 链不表态时才轮到「你指的就是你要贴的那个东西吗」，
        // 最后才是焦点元素本身能不能写。
        if cursorOverFocusedElement == false { return false }
        return focusedEditable() ?? true
    }

    /// 只给一层角色的便利入口（等价于只传一层链）。
    public static func shouldPaste(
        cursorRole: String?,
        cursorOverFocusedElement: Bool? = nil,
        focusedEditable: () -> Bool?
    ) -> Bool {
        shouldPaste(
            cursorRoles: cursorRole.map { [$0] } ?? [],
            cursorOverFocusedElement: cursorOverFocusedElement,
            focusedEditable: focusedEditable
        )
    }

    /// 链上能一锤定音的角色。**文本入口优先于中键自用者**。
    private enum ChainClaim {
        case textInput
        case clickOwner
    }

    private static func chainClaim(_ chain: [String]) -> ChainClaim? {
        if chain.contains(where: textRoles.contains) { return .textInput }
        if chain.contains(where: clickOwnedRoles.contains) { return .clickOwner }
        return nil
    }
}
