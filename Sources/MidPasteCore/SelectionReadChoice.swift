import Foundation

/// 捕获侧「同一个选区，从几条 AX 读法里挑哪一条」。
///
/// ## 为什么需要它（实测，2026-10-12，macOS 27.2）
///
/// 飞书里选中一段多行文字，`AXSelectedText` 报 **211 字符 / 1 个换行**，而同一时刻
/// 用户自己 ⌘C 出来的剪贴板内容是 **220 字符 / 10 个换行**。非换行字符两边都是 210
/// —— 也就是说：**它不是少了几个字，而是把段内的软换行（`<br>`）整段拍平了**，
/// 只留段落边界。Chromium 系的 `AXSelectedText` 就是这么算的。
///
/// 于是「AX 读到了」和「AX 读对了」是两件事，而旧代码只判前者
/// （`capture.text == nil` 才兜底），所以这种**结构性不保真**会一路静默到上屏。
///
/// 标尺用 `kAXSelectedTextRangeAttribute` 的 `length`：它是**选区本身的长度**，
/// 不受「怎么把选区变成字符串」那套逻辑影响。谁的长度对得上它，谁就是真文本。
///
/// 这条规矩与 app 无关，也没有白名单：判据是**量出来的长度**，不是猜的 app 名单。
public enum SelectionReadRoute: String, Equatable, Sendable {
    /// `kAXSelectedTextAttribute` —— 最快、最通用，但 Chromium 系会把软换行拍平。
    case selectedText
    /// `kAXStringForRangeParameterizedAttribute` —— 按选区范围读底层字符串。
    case stringForRange
    /// `AXSelectedTextMarkerRange` + `AXStringForTextMarkerRange` —— Chromium 给
    /// VoiceOver 用的那套 text marker 接口。
    case textMarker
}

/// 一条读法的结果。
public struct SelectionReadCandidate: Equatable, Sendable {
    public var route: SelectionReadRoute
    public var text: String

    public init(route: SelectionReadRoute, text: String) {
        self.route = route
        self.text = text
    }

    /// 按 UTF-16 单元算长度——AX 的范围本来就是 UTF-16 语义
    /// （`NSRange` 同源），拿 `String.count`（字形簇）比会错开。
    public var units: Int { text.utf16.count }
}

/// 挑完之后的事实。**每一步都要能说清「凭什么」**，所以长度全带出来。
public struct SelectionReadDecision: Equatable, Sendable {
    public var chosen: SelectionReadCandidate
    /// 选区范围说这次该有多少单元（读不到范围时为 nil）。
    public var expectedUnits: Int?
    /// 选出来的这条比范围**短**多少。>0 就是一次可量化的结构性不保真。
    public var missingUnits: Int
    /// 有没有哪条读法**正好**对上范围长度。对上 = 这次读到的就是真文本。
    public var matchedRange: Bool

    public init(
        chosen: SelectionReadCandidate,
        expectedUnits: Int?,
        missingUnits: Int,
        matchedRange: Bool
    ) {
        self.chosen = chosen
        self.expectedUnits = expectedUnits
        self.missingUnits = missingUnits
        self.matchedRange = matchedRange
    }

    /// 日志用的一行摘要：几条读法各多长、范围多长、最后用了谁。
    public func summary(_ all: [SelectionReadCandidate]) -> String {
        let parts = all.map { "\($0.route.rawValue)=\($0.units)" }
        let range = expectedUnits.map(String.init) ?? "?"
        let tail = matchedRange ? "对上范围" : "少 \(missingUnits) 单元"
        return (parts + ["范围=\(range)", "采用=\(chosen.route.rawValue)", tail])
            .joined(separator: " ")
    }
}

public enum SelectionReadChoice {
    /// 长度相同时的取用顺序：`selectedText` 最便宜，其次是两条更贵的参数化读法。
    public static let routePriority: [SelectionReadRoute] = [
        .selectedText, .stringForRange, .textMarker,
    ]

    /// 长优先、同长按 `routePriority`——两级都是全序，所以结果是确定的
    /// （不用 `max(by:)`：它在等长时取哪一条是实现细节，日志会跟着抖）。
    private static func preferFirst(
        _ a: SelectionReadCandidate, _ b: SelectionReadCandidate
    ) -> Bool {
        if a.units != b.units { return a.units > b.units }
        let ia = routePriority.firstIndex(of: a.route) ?? routePriority.count
        let ib = routePriority.firstIndex(of: b.route) ?? routePriority.count
        return ia < ib
    }

    /// 挑一条最可信的读法。
    ///
    /// 规则（按优先级，每条都有来源）：
    ///
    /// 1. **比范围长的候选直接扔。** 选区范围说这次只选了 N 个单元，谁比 N 还长
    ///    谁就不是这个选区（实测风险：text marker 那条在某些 app 上会返回整篇文档）。
    ///    宁可少读，也不能把整篇文档贴出去。
    /// 2. **长度正好等于范围的那条优先。** 对上 = 有据可依的保真。
    /// 3. **都对不上时取最长的一条**，并如实报出少了多少单元（`missingUnits > 0`）。
    ///    这一步只是止损，不代表成功——调用方据此决定要不要走 ⌘C 兜底。
    /// 4. **没有可信范围时**（读不到范围，或**一条都没落在范围内**——那说明这个 app
    ///    的范围语义和我们以为的不是一回事，这把尺子本身不可信，拆掉）：
    ///    用 `selectedText`；它缺席才退到**最短**的一条（没有尺子的时候，「最长」
    ///    往往正是「把整篇文档返回了」的那种坏读法）。
    public static func decide(
        candidates: [SelectionReadCandidate],
        selectedRangeLength: Int?
    ) -> SelectionReadDecision? {
        guard !candidates.isEmpty else { return nil }

        // 范围 <= 0 当作「没有范围」：那不是一个真选区，拿它当标尺只会误判。
        var expected = selectedRangeLength.flatMap { $0 > 0 ? $0 : nil }

        // 规则 1
        var usable = candidates
        if let target = expected {
            let within = candidates.filter { $0.units <= target }
            if within.isEmpty {
                expected = nil          // 尺子不可信，见规则 4
            } else {
                usable = within
            }
        }
        let ordered = usable.sorted(by: preferFirst)

        // 规则 4
        guard let expected else {
            let chosen = usable.first { $0.route == .selectedText } ?? ordered[ordered.count - 1]
            return SelectionReadDecision(
                chosen: chosen, expectedUnits: nil, missingUnits: 0, matchedRange: false
            )
        }

        // 规则 2
        if let exact = ordered.first(where: { $0.units == expected }) {
            return SelectionReadDecision(
                chosen: exact, expectedUnits: expected, missingUnits: 0, matchedRange: true
            )
        }

        // 规则 3
        let chosen = ordered[0]
        return SelectionReadDecision(
            chosen: chosen,
            expectedUnits: expected,
            missingUnits: max(0, expected - chosen.units),
            matchedRange: false
        )
    }
}
