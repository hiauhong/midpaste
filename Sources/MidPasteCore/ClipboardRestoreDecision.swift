import Foundation

/// ⌘C 兜底里**唯一有竞态**的那一步：什么时候可以把剪贴板恢复回去。
///
/// 为什么值得单独抽出来测：判错就会**覆盖用户刚复制的内容**——而这是这个工具
/// 最不能干的事（「不占系统剪贴板」本来就是它的核心承诺，兜底是不得已的例外，
/// 那就更不能反过来把用户的东西弄丢）。
///
/// 规则只有一条，但它是硬的：
///
/// > 只有在我们写入之后**没有任何人再动过**剪贴板时才恢复。
///
/// 做法是拿 `NSPasteboard.changeCount` 当版本号：写入后读一次，准备恢复前再读一次，
/// 两次相等才说明这期间没别人写过。
public enum ClipboardRestoreDecision: Equatable {
    /// 我们自己写入后没人再动过 → 可以安全地把原来的内容放回去。
    case restore
    /// 期间别人写过了（用户自己按了 ⌘C，或别的程序往剪贴板放了东西）
    /// → **绝不恢复**，留着用户的内容。
    case keepUserContent(now: Int)
    /// 我们压根没写进去（⌘C 没生效 / 目标 app 没东西可复制）→ 没什么可恢复的。
    case nothingWritten

    /// - Parameters:
    ///   - wroteAt: 我们写入后读到的 `changeCount`；nil 表示没写成。
    ///   - now: 准备恢复前再读到的 `changeCount`。
    public static func decide(wroteAt: Int?, now: Int) -> ClipboardRestoreDecision {
        guard let wroteAt else { return .nothingWritten }
        return wroteAt == now ? .restore : .keepUserContent(now: now)
    }
}
