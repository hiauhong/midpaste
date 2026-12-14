import Foundation

/// 该不该为这个手势走 ⌘C 兜底。
///
/// 单独抽出来是因为它决定的是**要不要动用户的剪贴板**——这个工具唯一会碰剪贴板的
/// 场合。放在 Core 里才能脱离平台单测，而不是埋在事件 tap 的回调条件里靠读代码确认。
///
/// 为什么需要这道闸门（实测数据）：日志显示**几乎每次鼠标抬起都会触发一次捕获尝试**
/// ——点一下把光标放进输入框、点一下取消选中，都算。如果兜底对每次失败都跑，那就是
/// **每点一次鼠标都去动一次剪贴板**：快照、合成 ⌘C、再恢复。既浪费，也把
/// 「临时占用剪贴板」的窗口从「选中时」扩大到「每次点击」。
///
/// 而真正会选中文字的手势只有三类：
///
/// | 手势 | `didDrag` | `clickState` | 会选中吗 |
/// |---|---|---|---|
/// | 拖拽划选 | true | 1 | ✅ |
/// | 双击选词 | false | 2 | ✅ |
/// | 三击选段 | false | 3 | ✅ |
/// | 单击放光标 | false | 1 | ❌ 不可能 |
///
/// 所以判据就是「拖过 **或** 连击 ≥ 2」。注意它**与 app 无关**——这不是白名单，
/// 对谁都一样。
public enum ClipboardFallbackPolicy {
    /// 按住多久算「长按」。
    public static let longPressSeconds: TimeInterval = 0.6

    /// 移动多少像素才算「一次划选」。
    ///
    /// 取 4 而不是「动过就算」——那是踩过的坑：微信里长按消息（它自己的选中手势）时，
    /// 手抖一两个像素就会产生 `leftMouseDragged`，于是长按被误判成划选、
    /// 去合成 ⌘C，把长按弹出的菜单里的「复制」触发了、菜单被关掉，用户就选不中消息。
    /// 系统自己的拖拽判定阈值也在 3–5px 这个量级。
    public static let dragThresholdPoints: Double = 4

    public static func isDrag(distancePoints: Double) -> Bool {
        distancePoints >= dragThresholdPoints
    }

    /// - Parameters:
    ///   - didDrag: 按下到抬起之间鼠标移动过。
    ///   - clickState: 1 单击 / 2 双击 / 3 三击。
    ///   - heldSeconds: 按住时长。
    ///
    /// **按住不动很久 = 长按，不是选中文字。**
    /// 微信里长按消息是它自己的「选中消息」手势，而长按往往弹出菜单——菜单里的
    /// 「复制」多半就绑在 ⌘C 上，于是**我合成的那一下 ⌘C 正好把它触发、顺手把菜单关掉**，
    /// 用户就选不中了。日志里的旁证是那一串 `⌘C 兜底：剪贴板没变化`：
    /// ⌘C 被菜单吃掉了，什么都没复制出来。
    ///
    /// 注意**拖拽优先**：按住很久但一路在拖动，那就是慢速划选，照样要兜底——
    /// 精细选区经常拖上一两秒。
    public static func allowsFallback(
        didDrag: Bool,
        clickState: Int,
        heldSeconds: TimeInterval = 0
    ) -> Bool {
        if didDrag { return true }
        if heldSeconds >= longPressSeconds { return false }
        return clickState >= 2
    }

    // MARK: - 第二道闸门：AX 那边说没说「这里根本不是文本上下文」

    /// 手势闸门只管「这一下**有可能**选中文字」，它管不了「这里**有没有**文字可选」。
    /// 例如下面的场景。
    ///
    /// | 场景 | 手势闸门 | 结果 |
    /// |---|---|---|
    /// | Finder 里双击文件夹/空白处 | 放行（`clickState = 2`） | AX 读不到文字 → 合成 ⌘C → **系统提示音** |
    ///
    /// 那一下 ⌘C 为什么响：本机实测（macOS 27，Finder 前台）焦点元素是
    /// **`AXList`**——`AXSelectedText` 属性都不存在、`AXSelectedTextRange` 为 nil，
    /// 也就是「这里压根不是能选文字的地方」。⌘C 落到这种上下文上没人接收，
    /// AppKit 走 `noResponderFor:` → `NSBeep`，而用户把提示音设成了 `Tink.aiff`，
    /// 音色正是「水滴」。**响的不是 MidPaste 自己**（全仓没有任何 `NSBeep`/`NSSound`），
    /// 是 Finder 被喂了一下它处理不了的按键。
    ///
    /// 这是同类工具的老坑：Easydict 的 #1079（双击访达任何位置出声）、#111（Word 里
    /// 选中文本有复制提示音）、#667（拖动浏览器有提示音）都是它，修法也一样——
    /// **只在焦点元素确实像文本上下文时才动手**（其 PR #1087）。
    ///
    /// 判据沿用中键门禁那条哲学（见 `PasteDecision`）：**只用来否决，说不清就放行**。
    ///
    /// | `elementFound` | `editable` | 兜底 | 现实对应 |
    /// |---|---|---|---|
    /// | false | 任意 | ✅ | 微信 / kitty：AX 整个失明，它没否认什么 |
    /// | true | true | ✅ | 文本控件读不到文字——兜底的老本行 |
    /// | true | nil | ✅ | 元素说得出角色、能力探测却答不出：放行 |
    /// | true | false | ❌ | **Finder 的 `AXList`**、图标网格：明确不是文本上下文 |
    ///
    /// `editable` 来自 `AXRead.looksEditable`——**能力探测，不是角色白名单**
    /// （Electron / 浏览器里的 contenteditable 报 `AXWebArea` / `AXGroup`，
    /// 但支持 `AXSelectedText`，照样算 true）。
    ///
    /// - Parameters:
    ///   - elementFound: 焦点元素拿到了吗（`Capture.axElementFound`）。
    ///   - editable: 焦点元素像不像文本上下文；nil = 说不清。
    public static func allowsFallback(elementFound: Bool, editable: Bool?) -> Bool {
        guard elementFound else { return true }
        return editable != false
    }
}
