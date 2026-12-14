import Foundation

/// 一条被捕获的内容——MidPaste 的「第二缓冲区」里存的就是它。
///
/// 与 X11 PRIMARY 的关键差异：X11 持有的是**引用**（数据留在源程序堆内存里，
/// X server 只记「谁拥有」，源程序一退出就失效）；这里持有的是**快照**。
/// 所以捕获必须发生在 AX 还能读到的那一刻，不能延后——这也是为什么
/// 「选中 n 秒才算复制」那种设计在原理上就不成立。
public struct SelectionEntry: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        /// 鼠标选中后自动捕获。
        case selection
        /// 用户显式投放（热键、CLI、URL scheme）。
        case manual
    }

    public var text: String
    /// 源 app 的 bundle id。AX 树贫瘠的 app（kitty、微信）可能拿不到。
    public var sourceBundleID: String?
    public var sourceAppName: String?
    public var capturedAt: Date
    public var kind: Kind

    public init(
        text: String,
        sourceBundleID: String? = nil,
        sourceAppName: String? = nil,
        capturedAt: Date = Date(),
        kind: Kind = .selection
    ) {
        self.text = text
        self.sourceBundleID = sourceBundleID
        self.sourceAppName = sourceAppName
        self.capturedAt = capturedAt
        self.kind = kind
    }

    /// 「算不算有内容」的唯一判据：**至少有一个肉眼看得见的字符**。
    ///
    /// 这条规则比任何去抖计时器都重要。点一下把光标放进输入框、点一下取消
    /// 选中，都会让 AX 报回空选区或零长度选区。要是拿它覆盖缓冲，用户就会
    /// 遇到「我明明选了字，一按中键出来个空的」——而 X11 不会有这个问题，
    /// 因为它的 owner 只在显式 set 时变化。
    ///
    /// **「纯空白不算」还不够严，这是实测逼出来的（2026-10-04，Chromium）：**
    ///
    /// 双击网页播放器/图片/表情时，Chromium 把「选中的是个对象」报成
    /// **U+FFFC（OBJECT REPLACEMENT CHARACTER）**。它肉眼完全不可见，却不是
    /// 空白字符——只挡空白的话它会被当内容收下：缓冲区被一串 U+FFFC 顶掉、
    /// pill 闪一下「已复制」，而用户实际做的是「双击视频进全屏」。
    /// 本机真机日志里那种 `捕获 1字符 ← Google Chrome [AXWebArea]` 就是它。
    ///
    /// 所以判据是「有没有可见字符」：空白、控制/格式字符（`Cf`：零宽空格、
    /// BOM、软连字符…）、行/段/空格分隔符、以及 U+FFFC 都不算可见。
    /// **未分配码位（unassigned）仍算可见**——Swift 带的 Unicode 表可能比系统
    /// 旧，把刚加进 Unicode 的 emoji 判成「不可见」会误杀一次真捕获。
    public var isUsable: Bool {
        text.unicodeScalars.contains(where: SelectionEntry.isVisible)
    }

    /// 一个码位在「肉眼看得见吗」这个意义上算不算内容。定义见 `isUsable`。
    ///
    /// 抽成静态函数是因为它有两个调用方：`isUsable` 判内容、`menuTitle` 裁菜单标题。
    public static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
        // U+FFFC 的 generalCategory 是 So（符号，一般）——按类别筛根本筛不掉它，
        // 而它恰恰是这条规则存在的理由，所以单独点出来。
        if scalar == "\u{FFFC}" { return false }

        let properties = scalar.properties
        if properties.isWhitespace { return false }
        switch properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator:
            return false
        default:
            return true
        }
    }

    /// 菜单里那一行的显示文本：折叠空白、丢掉不可见字符、超长截断。
    ///
    /// 为什么不原样显示：菜单项标题里的换行会把整行截断（菜单只显示第一行），
    /// 而 U+FFFC（见 `isUsable`）根本渲染不出来——原样显示的话，用户会看到一条
    /// 「看着是空的」的历史，点下去却贴出一段不知道是什么的东西。
    /// 内容本身不变，变的只是**列表里的这一行怎么显示**。
    public func menuTitle(maxCharacters: Int = 40) -> String {
        let limit = max(1, maxCharacters)
        var collapsed = ""
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            guard Self.isVisible(scalar) else {
                // 空白类折成一个空格；U+FFFC 这类直接丢（它不是「空」，是「一个对象」）
                if scalar.properties.isWhitespace { pendingSpace = !collapsed.isEmpty }
                continue
            }
            if pendingSpace {
                collapsed.append(" ")
                pendingSpace = false
            }
            collapsed.unicodeScalars.append(scalar)
        }

        guard !collapsed.isEmpty else { return "（无可见字符）" }
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit - 1)) + "…"
    }

    /// 用于日志/NDJSON 的短摘要，永不打印全文（选区可能含机密）。
    public var redactedSummary: String {
        let n = text.count
        return "\(n)c/\(text.utf8.count)B"
    }
}
