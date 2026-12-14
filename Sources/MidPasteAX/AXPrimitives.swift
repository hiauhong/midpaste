import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MidPasteCore

/// 安全输入状态。
///
/// 密码框获得焦点时系统会打开 secure input，并**抑制合成的键盘事件**——上屏会
/// 静默失败（既不报错，也什么都没贴进去）。所以这是个必须在动手前就问一句的
/// 前置事实，而不是事后才发现的现象。
///
/// 顺带一提：往密码框里塞第二缓冲区的内容本来也不该做。所以这里的态度是
/// **直接拒绝**，而不是想办法绕过去。
public enum SecureInput {
    public static var isEnabled: Bool { IsSecureEventInputEnabled() }
}

/// 会话环境事实。
///
/// 存在的理由是一个踩过的误导：锁屏时 `SecureInput.isEnabled` 是 **true**——
/// 因为登录窗口自己就持有一个密码框。如果只报「有密码框持焦点，请让它失焦」，
/// 用户会去找一个根本不存在的窗口。得把「屏幕锁着」这个真因说出来。
public enum SessionInfo {
    /// 锁屏 / 无 GUI 会话。此时窗口拿不到键盘焦点，`verify` 里需要焦点的那几层
    /// 全都做不了。
    public static var isScreenLocked: Bool {
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
           let locked = dict["CGSSessionScreenIsLocked"] as? Bool, locked {
            return true
        }
        // 兜底：登录窗口在前台
        return frontmostBundleID == "com.apple.loginwindow"
    }

    public static var frontmostBundleID: String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    public static var frontmostName: String? {
        NSWorkspace.shared.frontmostApplication?.localizedName
    }
}

/// 已知的同类工具。
///
/// 为什么要单独列出来并**主动检查**：它们也会装自己的事件 tap、也会合成按键、
/// 也会吞中键。同时跑着的时候：
///
/// - 中键可能被它们先吞掉，MidPaste 根本收不到；
/// - 或者两边都贴一次，得到**双份**内容。
///
/// 两种结果看起来都像「MidPaste 有 bug」，所以必须在 `verify` 动手前就挡住，
/// 不能让它变成一个需要人去猜的假失败。
public enum CompetingTools {
    /// 前三个是真正实现「X11 式中键粘贴」的；`MiddleClick` 只是发中键事件，
    /// 但同样会干扰（它会把三指点按变成中键）。
    public static let known: [String] = [
        "com.mazide.marker",
        "net.getmarkerapp.marker",
        "com.lodestone.macpaste",
        "com.jitouch.MiddleClick",
    ]

    public static var running: [String] {
        NSWorkspace.shared.runningApplications
            .compactMap(\.bundleIdentifier)
            .filter { known.contains($0) }
    }
}

/// 辅助功能（AX）原语。探针与产品共用这一层，避免同一段 AX 读取写两遍。
///
/// 两条硬约束的**唯一落地处**：
///
/// 1. **每个 AX 调用都带超时上限。** `AXUIElementCopyAttributeValue` 是同步 IPC，
///    默认消息超时好几秒，目标进程一忙就一路阻塞。
/// 2. **调用方负责不在事件 tap 回调里调这里。** 这里只保证不无限阻塞，不保证便宜。
public enum AXAccess {
    /// 单次 AX IPC 的硬上限（秒）。0.25s 是「人还能接受，但不会觉得卡」的量级。
    public static let messagingTimeout: Float = 0.25

    public static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 弹系统授权引导。返回当前是否已授权（首次调用通常仍返回 false，要用户去勾）。
    @discardableResult
    public static func promptForTrust() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// 系统级元素是所有查询的入口，它自己的超时必须先设上。
    public static func systemWide() -> AXUIElement {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return element
    }

    /// 目标 app 也要挂一份——系统级元素的超时未必覆盖到它下面的调用。
    public static func applyTimeout(pid: pid_t) {
        AXUIElementSetMessagingTimeout(AXUIElementCreateApplication(pid), messagingTimeout)
    }
}

/// 一次焦点元素查询的结果。
///
/// **失败也要带 AXError**：「拿不到焦点元素」这五个字没法排查，必须知道到底是
/// 没权限（-25211）、目标无响应（-25204）还是「这个 app 没有焦点值」（-25212）。
public struct AXFocus {
    public var element: AXUIElement?
    public var error: AXError
    /// 一共问了几次。大于 1 说明是靠重试救回来的（Chromium 系常见）。
    public var attempts: Int = 1
    /// 走通的是哪条路线：`systemWide` / `frontmostApp`。
    public var route: String?

    public var failedReason: String? {
        guard element == nil else { return nil }
        switch error.rawValue {
        case -25211: return "无辅助功能权限"
        case -25204: return "目标进程无响应或超时"
        case -25212: return "该 app 没有可读的焦点元素（Chromium 系辅助功能树是懒加载的，首次访问常常来不及）"
        default: return "AXError \(error.rawValue)"
        }
    }
}

/// 门禁一次要问齐的两条焦点事实。
///
/// 为什么要合成一次（而不是各问一遍）：两者都从**同一个**焦点元素读出来，而
/// Chromium 系的焦点查询常常要走重试（见 `focusedElement`）。合成一次 = 重试
/// 只付一遍，而且两条事实保证来自**同一次**查询，不会出现「可写这个结论属于上一次
/// 焦点」的错配。
public struct AXFocusFacts {
    /// nil = AX 树说不清（kitty / 微信那种）。
    public var editable: Bool?
    /// 光标是否落在焦点元素的 frame 里；nil = 不知道（元素或 frame 读不到）。
    public var cursorOverFocusedElement: Bool?

    public init(editable: Bool? = nil, cursorOverFocusedElement: Bool? = nil) {
        self.editable = editable
        self.cursorOverFocusedElement = cursorOverFocusedElement
    }
}

/// 只读原语。
public enum AXRead {
    /// 读属性。**`readable` 和 `value` 要分开看**：读到了但不是字符串时
    /// `readable == true` 而 `value == nil`——这两件事对诊断意义完全不同。
    public static func attribute(_ element: AXUIElement, _ name: CFString) -> (readable: Bool, value: String?) {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, name, &ref)
        guard err == .success, let ref else { return (false, nil) }
        return (true, ref as? String)
    }

    public static func role(of element: AXUIElement) -> String? {
        attribute(element, kAXRoleAttribute as CFString).value
    }

    public static func selectedText(_ element: AXUIElement) -> (readable: Bool, value: String?) {
        attribute(element, kAXSelectedTextAttribute as CFString)
    }

    public static func value(_ element: AXUIElement) -> (readable: Bool, value: String?) {
        attribute(element, kAXValueAttribute as CFString)
    }

    public static func selectedRange(_ element: AXUIElement) -> SelectionRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &ref) == .success,
              let ref else { return nil }
        var range = CFRange()
        let axValue = unsafeBitCast(ref, to: AXValue.self)
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return SelectionRange(location: range.location, length: range.length)
    }

    /// 按选区范围读底层字符串（参数化属性）。
    ///
    /// 存在的理由是 `kAXSelectedTextAttribute` 会**丢软换行**（实测：飞书里一段
    /// 多行文字报 211 字符 / 1 个换行，真值是 220 / 10）。范围那条路读的是同一段
    /// 文字的底层表示，两边的长度一比就知道谁被拍平了——判据见 `SelectionReadChoice`。
    ///
    /// 这是一次同步 IPC，比读属性贵，所以只在「范围说这次读少了」时才问它。
    public static func stringForRange(
        _ element: AXUIElement, _ range: SelectionRange
    ) -> (readable: Bool, value: String?) {
        var cf = CFRange(location: range.location, length: range.length)
        guard let axRange = AXValueCreate(.cfRange, &cf) else { return (false, nil) }
        return parameterized(element, kAXStringForRangeParameterizedAttribute as CFString, axRange)
    }

    /// text marker 那一套：`AXSelectedTextMarkerRange` 拿范围，再问
    /// `AXStringForTextMarkerRange` 要字符串。Chromium 给 VoiceOver 用的就是它。
    ///
    /// 注意这条路**可能返回比选区大得多的一段**（有的 app 会把整篇文档吐出来），
    /// 所以调用方必须拿范围长度当上限过滤——`SelectionReadChoice` 规则 1 干这个。
    public static func stringForTextMarkerRange(
        _ element: AXUIElement
    ) -> (readable: Bool, value: String?) {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, "AXSelectedTextMarkerRange" as CFString, &ref
        ) == .success, let ref else { return (false, nil) }
        return parameterized(element, "AXStringForTextMarkerRange" as CFString, ref)
    }

    /// 参数化属性的公共出口。`readable` 与 `value` 分开看，和 `attribute` 一致：
    /// 读通了但不是字符串（比如只给了别的类型）算 `readable == true, value == nil`。
    private static func parameterized(
        _ element: AXUIElement, _ name: CFString, _ parameter: CFTypeRef
    ) -> (readable: Bool, value: String?) {
        var ref: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(element, name, parameter, &ref)
        guard err == .success, let ref else { return (false, nil) }
        // 有的 app 只实现富文本那一版，顺手认了（要的是纯文本，不是样式）
        if let attributed = ref as? NSAttributedString { return (true, attributed.string) }
        return (true, ref as? String)
    }

    public static func isSelectedTextSettable(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(
            element, kAXSelectedTextAttribute as CFString, &settable
        ) == .success else { return false }
        return settable.boolValue
    }

    /// 元素在屏幕上的 frame。坐标系与命中测试一致：**主屏左上角为原点、单位是点**，
    /// 所以它的结果可以直接和 `AXUIElementCopyElementAtPosition` 用的那个点比。
    ///
    /// 读不到（属性缺失、AXValue 类型不对）返回 nil——注意**它和「frame 是空的」
    /// 是两件事**：空 frame（0×0）说明这个元素没有可点的区域，调用方同样该按
    /// 「说不清」处理，别把它当成「光标不在里面」。
    public static func frame(of element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXPositionAttribute as CFString, &positionRef
        ) == .success, let positionRef,
        AXUIElementCopyAttributeValue(
            element, kAXSizeAttribute as CFString, &sizeRef
        ) == .success, let sizeRef else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(positionRef, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeBitCast(sizeRef, to: AXValue.self), .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    /// 拿当前焦点元素。**两条路线 + 重试，一个都不能省。**
    ///
    /// 路线① 系统级元素的 `kAXFocusedUIElementAttribute` —— 常规做法，
    /// textsync 实测也只走这条。
    ///
    /// 路线② 退到「前台 app 自己的焦点元素」。
    ///
    /// 重试是实测逼出来的（macOS 27.0，本机）：
    ///
    /// | app | `kAXFocusedUIElement` |
    /// |---|---|
    /// | Finder / TextEdit 等原生 | `err=0` ✅ |
    /// | **Chrome / Chromium / Electron** | **`-25212`（noValue）** ❌ |
    ///
    /// Chromium 系的辅助功能树是**懒加载**的：第一次问它往往还没建好，直接回
    /// 「没有值」；**等一会儿再问同样的查询就成功了**（实测隔约 0.7s）。而
    /// `roleAtCursor` 那条路不受影响（命中测试一直好用），所以症状很迷惑——
    /// 光标 role 读得到、选区却永远读不到。
    ///
    /// 没有重试的话，这等于「在 Chrome / VS Code / 各类 Electron app 里，
    /// 选中捕获 100% 失效」——而这些恰恰是最常用的 app。
    ///
    /// 重试是安全的：捕获本身跑在专用串行队列上、异步完成，用户按中键之前
    /// 缓冲区就绪即可，几百毫秒的代价无感。
    public static func focusedElement(
        retries: Int = 6,
        retryDelay: TimeInterval = 0.25
    ) -> AXFocus {
        var last = AXFocus(element: nil, error: .cannotComplete)

        for attempt in 0...max(0, retries) {
            // 路线①
            var ref: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(
                AXAccess.systemWide(), kAXFocusedUIElementAttribute as CFString, &ref
            )
            if err == .success, let ref {
                return AXFocus(
                    element: unsafeBitCast(ref, to: AXUIElement.self),
                    error: .success, attempts: attempt + 1, route: "systemWide"
                )
            }
            last = AXFocus(element: nil, error: err, attempts: attempt + 1)

            // 路线②
            if let element = frontmostAppFocusedElement() {
                return AXFocus(
                    element: element, error: .success,
                    attempts: attempt + 1, route: "frontmostApp"
                )
            }

            if attempt < retries { usleep(useconds_t(retryDelay * 1_000_000)) }
        }
        return last
    }

    /// 前台 app 自己的焦点元素。`NSWorkspace.frontmostApplication` 不依赖 AX，
    /// 所以恰好绕开了路线①失败的那一环。
    private static func frontmostAppFocusedElement() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        // 超时必须设在**同一个**元素上——另建一个 app 元素去设是没用的
        AXUIElementSetMessagingTimeout(appElement, AXAccess.messagingTimeout)

        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            appElement, kAXFocusedUIElementAttribute as CFString, &ref
        )
        guard err == .success, let ref else { return nil }
        return unsafeBitCast(ref, to: AXUIElement.self)
    }

    public static func appInfo(for element: AXUIElement) -> (pid: pid_t?, bundleID: String?, name: String?) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return (nil, nil, nil) }
        let app = NSRunningApplication(processIdentifier: pid)
        return (pid, app?.bundleIdentifier, app?.localizedName)
    }

    /// 光标正下方那个元素的角色——中键门禁的**唯一位置信号**。
    ///
    /// 它出了名的不可靠：web / Electron 内容在输入框上也报 `AXGroup`，AX 树贫瘠的
    /// app 什么都报不出来。所以产品里它只配用来**否决**（见 `PasteDecision`）。
    public static func roleAtCursor(_ point: CGPoint) -> String? {
        rolesAtCursor(point, upTo: 1).first
    }

    /// 光标命中处**从最深层往上**的角色链。
    ///
    /// 为什么要链而不是一个角色（实测，macOS 27.0）：**Chrome 书签在命中测试里报的是
    /// `AXGroup`**，真正要用中键的按钮是它的祖先。只看最深层的话 `AXGroup` 既不文本、
    /// 也不在「自己要用中键」的名单里，于是回落到焦点元素——焦点在输入框就粘贴了。
    ///
    /// **深度为什么是 6（实测，2026-10-04）**：bilibili 搜索结果页的封面，链是
    /// `AXImage ← AXGroup ← AXGroup ← AXGroup ← AXLink ← …`——链接在**第 5 层**
    /// （下标 4）。原来的 4 层刚好差一层，于是「封面」这个链接对门禁**完全不可见**，
    /// 中键被当成粘贴，用户开不了新标签页（真机日志：`光标链=AXImage ← AXGroup ←
    /// AXGroup ← AXGroup 焦点可写=是` 后面跟着「中键 → 接管」）。留一层余量取 6。
    ///
    /// 同一次实测的成本（同一台机器，400 次取平均）：
    ///
    /// | 深度 | ms/次 |
    /// |---|---|
    /// | 1 | 0.37 |
    /// | 4 | 0.56 |
    /// | **6** | **0.75** |
    /// | 8 | 1.07 |
    ///
    /// 刷新由指针移动触发（`CaptureTap.pointerRefreshInterval` = 50ms，即每秒最多 20 次），
    /// 所以 4 → 6 多出来的 0.2ms 约等于 0.4% 单核——多买一层余量很划算。
    /// **再深就不是白拿的了**：链上每多一层就多一次「祖先里有按钮 → 否决」的机会，
    /// 而那会把本该粘贴的中键放行掉。
    public static func rolesAtCursor(_ point: CGPoint, upTo depth: Int = 6) -> [String] {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            AXAccess.systemWide(), Float(point.x), Float(point.y), &hit
        ) == .success, let hit else { return [] }

        var roles: [String] = []
        var current: AXUIElement? = hit
        var level = 0
        while let element = current, level < max(1, depth) {
            if let name = role(of: element) { roles.append(name) }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                element, kAXParentAttribute as CFString, &parentRef
            ) == .success, let parentRef else { break }
            current = unsafeBitCast(parentRef, to: AXUIElement.self)
            level += 1
        }
        return roles
    }

    /// 「焦点是不是能写字的地方」——**能力探测，不是角色白名单**。
    ///
    /// 纯 role 白名单太窄：Electron / 浏览器里的 contenteditable 常常报
    /// `AXWebArea` / `AXGroup`，会被误杀。放宽成「role 命中 **或** 支持
    /// `AXSelectedText` / `AXSelectedTextRange`」——后者是所有文本控件都具备的
    /// 能力，按钮和列表没有。
    ///
    /// 答 **nil = 这个 app 的 AX 树说不清**（kitty / 微信），调用方据此决定
    /// 是否放行，别把 nil 当成 false。
    public static func looksEditable(_ element: AXUIElement) -> Bool? {
        if let role = role(of: element), PasteDecision.textRoles.contains(role) { return true }

        let hasSelectedText = selectedText(element).readable
        let hasRange = selectedRange(element) != nil
        if hasSelectedText || hasRange { return true }

        return role(of: element) == nil ? nil : false
    }

    /// 门禁用：只问一两次。
    ///
    /// 这里**顺带承担了「预热」的职责**——每次左键按下都问一次，等于替 Chromium 系
    /// app 提前开始建辅助功能树；等鼠标抬起真正要捕获时，树通常已经就绪。
    /// 所以它不需要那么多次重试，但**必须真的发这次请求**。
    public static func focusedEditable(
        retries: Int = 1,
        retryDelay: TimeInterval = 0.12
    ) -> Bool? {
        guard let element = focusedElement(retries: retries, retryDelay: retryDelay).element else {
            return nil
        }
        return looksEditable(element)
    }

    /// 门禁要的两条焦点事实，**一次问齐**（见 `AXFocusFacts`）。
    ///
    /// `cursorOverFocusedElement` 的判据是「光标点是否落在焦点元素的 frame 里」。
    /// 之所以用 frame 而不是「命中元素和焦点元素是不是同一个」：web / Electron 里
    /// 命中的往往是输入框外面套着的那一层（`AXGroup`），同一个东西问两次会得到
    /// 两个不同的元素对象，比 frame 判据脆得多。
    ///
    /// **读不到 frame（或 frame 是空的）时答 nil，不答 false。** 这条分寸很重要：
    /// nil 会让门禁退回「故意的一次点击应该赢」（粘贴），false 会直接否决。
    /// 少数 app（AX 树贫瘠的那种）本来就给不出有意义的 frame，把它们的「读不到」
    /// 当成「光标不在焦点上」，就会变成一个新造的「中键没反应」。
    public static func focusedFacts(
        at point: CGPoint,
        retries: Int = 1,
        retryDelay: TimeInterval = 0.12
    ) -> AXFocusFacts {
        guard let element = focusedElement(retries: retries, retryDelay: retryDelay).element else {
            return AXFocusFacts(editable: nil, cursorOverFocusedElement: nil)
        }
        let editable = looksEditable(element)
        guard let frame = frame(of: element), frame.width >= 1, frame.height >= 1 else {
            return AXFocusFacts(editable: editable, cursorOverFocusedElement: nil)
        }
        return AXFocusFacts(
            editable: editable,
            cursorOverFocusedElement: frame.contains(point)
        )
    }
}

/// 写入原语。
public enum AXWrite {
    /// 用 `kAXSelectedText` 写入，并**读回校验**。
    ///
    /// 注意这一级天生是「替换选区」语义，不是「插入」：空输入框里没有选区可替换，
    /// 通常直接失败。所以它是**备用**路径，主路径是键盘事件（见 `Paster`）。
    ///
    /// 也不能把 `success` 当成功——不少 app 会「假装接受」（`AXWriteVerdict.fakeSuccess`）。
    public static func setSelectedText(_ text: String, into element: AXUIElement) -> AXWriteVerdict {
        guard AXRead.isSelectedTextSettable(element) else { return .notSettable }

        let before = AXRead.value(element).value
        let apiSucceeded = AXUIElementSetAttributeValue(
            element, kAXSelectedTextAttribute as CFString, text as CFTypeRef
        ) == .success
        let after = AXRead.value(element).value

        return AXWriteVerdict.judge(
            apiSucceeded: apiSucceeded, settable: true, before: before, after: after
        )
    }

    /// **原地写回测试**（M0 探针专用）：把原样的文字写回去，只看选区范围动不动。
    ///
    /// 不用 `AXValue` 判：内容本来就是原样，值不变才是正常的，用值判会把真成功
    /// 全判成假成功。范围才是信号——真写进去会把选区替换掉。对用户文档零风险。
    public static func inPlaceWriteTest(
        _ element: AXUIElement,
        sameText: String,
        rangeBefore: SelectionRange?
    ) -> AXWriteVerdict {
        guard AXRead.isSelectedTextSettable(element) else { return .notSettable }

        let apiSucceeded = AXUIElementSetAttributeValue(
            element, kAXSelectedTextAttribute as CFString, sameText as CFTypeRef
        ) == .success

        return AXWriteVerdict.judgeInPlaceWrite(
            apiSucceeded: apiSucceeded,
            settable: true,
            rangeBefore: rangeBefore,
            rangeAfter: AXRead.selectedRange(element)
        )
    }
}
