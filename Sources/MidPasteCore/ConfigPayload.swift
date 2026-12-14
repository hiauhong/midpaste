import Foundation

/// 落盘配置的**内容**——不含文件路径与读写（那一半留在产品里：Core 不许有持久化路径）。
///
/// 放 Core 的唯一理由是它的**解码容错**必须能脱离平台与权限被测到。这个坑是真踩过的：
///
/// > 2026-10-12 往这个结构里加了一个新字段，Swift 合成出来的 `Decodable` 对
/// > **带默认值的字段并不兜底**——老配置文件里没有这个键，解码直接抛 `keyNotFound`。
/// > 而 `Config.load()` 的既定策略是「读不出来就当作空配置」，于是**用户已有的
/// > 配置被静默丢掉**（`menuBarIcon` 变 nil → 菜单栏图标悄悄退回兜底那个字母 M）。
/// > 界面上没有任何提示，用户只能看到「图标怎么变回老版本了」。
///
/// 所以这里**手写 `init(from:)`：每个键都是 `decodeIfPresent` + 默认值**。
/// 以后加字段、删字段都不会再破坏旧文件；文件里多出来的未知键也自然被忽略。
///
/// （反向不成立：新版本写出的文件给**更老**的二进制读，那边没有容错，还是会失败。
///   这是单向兼容——旧版本没法改，只能保证新版读得懂老文件。）
public struct ConfigPayload: Codable, Equatable, Sendable {
    /// 这些 bundle id 里**不再合成 ⌘C**。
    ///
    /// 存在的理由是一个**真实且无法自动解决**的冲突（实测）：微信里「多选消息」是它
    /// 自己的交互模式，而**在这个模式里「复制」就是结束会话的动作**。我们的 ⌘C 兜底
    /// 等于替你按了复制，于是选择会话被关掉——日志里能看到复制的字符数在递增
    /// （393→449→505），正是你一次次把更多消息加进多选的过程。
    ///
    /// 而微信不通过辅助功能暴露任何「我现在在多选模式」的信号，它的拖拽在手势层面
    /// 和正常划选**完全一样**。所以「能读微信的选区」和「不打断微信自己的选择」这两件
    /// 事在微信里是**根本冲突**的，只能由你选。加进来就表示「在这个 app 里宁可读不到，
    /// 也不要打断它自己的手势」。
    public var noClipboardFallbackFor: [String]

    /// 这些 bundle id 里**优先走 ⌘C 兜底**——哪怕 AX 已经读到了东西。
    ///
    /// 另一类 app（实测：飞书 / Chromium 系）AX 读得到但**结构上不保真**：段内软换行
    /// 被拍平。捕获侧现在会拿选区范围长度当标尺自动发现这种情况（见
    /// `SelectionReadChoice`），正常不用配；这个开关是**逃生口**——万一某个 app 的范围
    /// 长度也不可信、自动那条路认不出来，加进来就能立刻生效，不用重新编译、
    /// 不用重新授权。
    ///
    /// 代价要说清楚：这条路上会**临时占用剪贴板**（快照 → 合成 ⌘C → 取走 → 恢复），
    /// 所以和 `noClipboardFallbackFor` 一样，是「你来选」的开关，不是默认值。
    public var preferClipboardFor: [String]

    /// 菜单栏图标用哪个 SVG（`assets/menubar/<名字>.svg`，不用带后缀）。
    /// 不填则用默认值。**改这个不需要重新编译**——图标是运行时按名字找文件加载的，
    /// 换完重启一下进程即可。这样你可以自己试，不用每次找我改代码。
    public var menuBarIcon: String?

    public init(
        noClipboardFallbackFor: [String] = [],
        preferClipboardFor: [String] = [],
        menuBarIcon: String? = nil
    ) {
        self.noClipboardFallbackFor = noClipboardFallbackFor
        self.preferClipboardFor = preferClipboardFor
        self.menuBarIcon = menuBarIcon
    }

    private enum CodingKeys: String, CodingKey {
        case noClipboardFallbackFor, preferClipboardFor, menuBarIcon
    }

    /// 见类型注释：**每个键都必须 `decodeIfPresent`**，缺键就是默认值。
    ///
    /// `encode(to:)` 仍然用编译器合成的（三个键都写全），所以新旧文件的差异只在读取侧。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        noClipboardFallbackFor = try container
            .decodeIfPresent([String].self, forKey: .noClipboardFallbackFor) ?? []
        preferClipboardFor = try container
            .decodeIfPresent([String].self, forKey: .preferClipboardFor) ?? []
        menuBarIcon = try container.decodeIfPresent(String.self, forKey: .menuBarIcon)
    }

    public func allowsClipboardFallback(for bundleID: String?) -> Bool {
        guard let bundleID else { return true }
        return !noClipboardFallbackFor.contains(bundleID)
    }

    /// 这个 app 是不是「宁可动剪贴板也要拿全」（见 `preferClipboardFor`）。
    public func prefersClipboardFallback(for bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return preferClipboardFor.contains(bundleID)
    }
}
