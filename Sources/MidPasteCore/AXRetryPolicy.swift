import Foundation

/// AX 在某个 app 上到底能不能用——用它决定两件事：
///
/// 1. **值不值得为重试等下去**（懒加载的 app 值得等，没实现的等也没用）。
/// 2. **要不要为它走 ⌘C 兜底**（自动维护的那份"白名单"）。
///
/// ## 为什么第二件事需要一个自动维护的名单
///
/// 兜底会动用户的剪贴板，所以要尽可能少用。而「这个 app 需不需要兜底」是**观察得到**的：
///
/// | app | AX 读出过文字吗 | 需要兜底吗 |
/// |---|---|---|
/// | TextEdit / Chrome / 提醒事项 | 读出过 | **不需要**——它们那条路是通的 |
/// | 微信 / kitty | 从来没读到过 | **需要**——它们压根没实现 AX |
///
/// 没有这份名单的时候，兜底是全局的：在 Chrome 里空白处拖一下（什么都没选中）也会
/// 白跑一遍「快照剪贴板 → 合成 ⌘C → 恢复」。有了它，剪贴板只在真正需要的 app 里被动。
///
/// ## 实测数据（macOS 27.0）
///
/// | app | AX 焦点元素 | 该等多久 |
/// |---|---|---|
/// | Finder / TextEdit / 提醒事项 | 立刻可用 | 0 |
/// | Chrome / VS Code（**懒加载**） | 冷态失败，约 4 秒后可用 | 值得等满 |
/// | 微信 / kitty（**没实现**） | 永远失败 | **一秒都不该等** |
///
/// 之前对谁都重试 6 次 × 250ms，于是微信里每次捕获都先白等约 1.6 秒才轮到兜底——
/// 这三类需要的等待差了三个数量级，一个固定值不可能都对。
///
/// 判定全部靠**观察**，不靠人工维护的 app 名单。
public enum AXRetryPolicy {
    /// 某个 app 的观察记录。
    public struct Profile: Equatable, Sendable, Codable {
        /// 拿到过焦点元素的次数。
        public var successes: Int
        /// 连续拿不到元素的次数。
        public var consecutiveFailures: Int
        /// **AX 真的读出过文字的次数。** 这个字段决定要不要为它走 ⌘C 兜底。
        public var textCaptures: Int
        public init(
            successes: Int = 0,
            consecutiveFailures: Int = 0,
            textCaptures: Int = 0
        ) {
            self.successes = successes
            self.consecutiveFailures = consecutiveFailures
            self.textCaptures = textCaptures
        }
    }

    /// 这次该重试几次、每次等多久。
    public struct Budget: Equatable, Sendable {
        public var retries: Int
        public var delay: TimeInterval

        /// 最坏情况下要等多久——就是用户感受到的「慢」。
        public var worstCase: TimeInterval { Double(retries) * delay }
    }

    public static let blindAfterFailures = 3

    public static let lazyBudget = Budget(retries: 6, delay: 0.25)
    public static let probationBudget = Budget(retries: 2, delay: 0.15)
    public static let blindBudget = Budget(retries: 0, delay: 0)

    // MARK: - 重试预算

    public static func budget(for profile: Profile) -> Budget {
        guard profile.successes == 0 else { return lazyBudget }
        return profile.consecutiveFailures >= blindAfterFailures ? blindBudget : probationBudget
    }

    // MARK: - 自动维护的白名单

    /// 要不要为这个 app 走 ⌘C 兜底。
    ///
    /// **只要 AX 从它这里读出过文字，就不再兜底**——那条路是通的，读不到多半就是
    /// 眼下真没有选区，再去动剪贴板纯属多余。
    ///
    /// 反过来说：从没读到过的 app（包括还没见过的）都要兜底，所以新装的 AX 失明 app
    /// 第一次就能用，不需要谁去登记。
    public static func allowsClipboardFallback(for profile: Profile) -> Bool {
        profile.textCaptures == 0
    }

    // MARK: - 记录观察

    /// 记一次捕获结果。
    ///
    /// 注意「拿到元素但没选中文字」**算元素成功**——那说明 AX 在这个 app 上是通的，
    /// 只是眼下没有选区。把它当失败会让一个正常 app 被误判成失明。
    public static func record(
        elementFound: Bool,
        text: String?,
        into profile: inout Profile
    ) {
        if elementFound {
            profile.successes += 1
            profile.consecutiveFailures = 0
        } else {
            profile.consecutiveFailures += 1
        }

        if let text, !text.isEmpty {
            profile.textCaptures += 1
        }
        // 曾经想过一条「连续多次读不到就撤销可靠判定」的自愈规则，**实测证明它有害**：
        // 「没读到文字」在正常使用里极常见（点一下放光标、空白处拖一下都算），
        // 于是 5 次普通点击就把 Chrome 误撤销了，剪贴板跟着白动。
        // 假阳性远高于真阳性，所以撤掉。真要重置：删掉
        // ~/.local/state/midpaste/ax-profiles.json 即可（文件里只有 bundle id 和计数）。
    }
}
