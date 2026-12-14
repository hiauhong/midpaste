import ApplicationServices
import CoreGraphics
import Foundation
import MidPasteAX
import MidPasteCore

/// 捕获侧：把「当前焦点元素里的选中文字」读出来。
///
/// **这个调用绝不可以在事件 tap 回调里执行**：
/// 同步 IPC，目标进程一忙就阻塞；回调超时会让系统直接停掉 tap，而中键检测
/// 就靠它，症状是「用着用着中键突然不粘贴了」。所以 `Engine` 一律把它派发到
/// 专用串行队列上。
enum AXCapture {
    struct Capture {
        var text: String?
        var bundleID: String?
        var appName: String?
        var role: String?
        var focusError: AXError?
        var latencyMS: Double
        /// 焦点查询一共问了几次；>1 说明是靠重试救回来的（Chromium 系常见）。
        var attempts: Int = 1
        /// 走通的路线：`systemWide` / `frontmostApp` / nil（没走通）。
        var route: String?
        /// 这条内容是靠 ⌘C 兜底拿到的（该 app 的 AX 树里根本没有选区）。
        var viaClipboardFallback = false

        /// 「焦点元素像不像能选文字的文本上下文」——**能力探测，三态**
        /// （`AXRead.looksEditable`：role 命中文本角色，或支持 `AXSelectedText` /
        /// `AXSelectedTextRange`）。
        ///
        /// 它是兜底的第二道闸门：`false` 表示这个元素**明确不是**文本上下文
        /// （真机实测 Finder 的焦点元素是 `AXList`），那就不能拿 ⌘C 去赌——
        /// 在 Finder 里双击文件夹正是这么响出系统提示音的。见
        /// `ClipboardFallbackPolicy.allowsFallback(elementFound:editable:)`。
        ///
        /// 元素都拿不到时保持 nil。**nil 和 false 必须分开**：nil 是「AX 失明，
        /// 说不清」（微信 / kitty 靠兜底活着），false 才是「明确不是文本上下文」。
        var editable: Bool?

        /// 这次用的是哪条读法（见 `SelectionReadChoice`）。
        var readRoute: SelectionReadRoute?
        /// 选区范围说该有多少个 UTF-16 单元；读不到范围时为 nil。
        var expectedUnits: Int?
        /// 选出来的文本比选区范围**短**多少。>0 = 一次可量化的结构性不保真
        /// （实测：飞书里 `AXSelectedText` 211 vs 真值 220）。Engine 据此决定要不要兜底。
        var missingUnits = 0
        /// 日志摘要：几条读法各多长、范围多长、最后用了谁。
        var readSummary: String?

        /// 焦点元素拿到了吗。**注意「拿到元素但没选中文字」也算 true**——
        /// 它说明 AX 在这个 app 上是通的，只是眼下没有选区。区分这两件事很重要：
        /// 分不清就会把一个正常 app 误判成「辅助功能失明」，然后停止为它重试。
        var axElementFound: Bool { focusError == nil }

        /// 「算不算读到了内容」——**与 `SelectionEntry.isUsable` 用的是同一条规则**。
        ///
        /// 这里原本自己写了一份「非空白」，与缓冲的判据分了家。分家的后果是
        /// `verify` 报「读到了」而缓冲其实拒收（或者反过来），两边各说各话。
        /// 现在只留一条判据，`SelectionEntry` 说了算。
        var hasText: Bool {
            guard let text else { return false }
            return SelectionEntry(text: text).isUsable
        }

        /// 重试救回来时在日志里明说——否则「为什么 Chrome 里要慢一点」永远查不清。
        var retryNote: String {
            var note = attempts > 1 ? " (重试\(attempts)次, \(route ?? "?"))" : ""
            if viaClipboardFallback { note += " (⌘C 兜底)" }
            return note
        }

        var failureReason: String? {
            guard text == nil else { return nil }
            guard let focusError else { return "该 app 不暴露 AXSelectedText" }
            switch focusError.rawValue {
            case -25211: return "无辅助功能权限"
            case -25204: return "目标进程无响应或超时"
            // 注意**不要**在这里断言原因：懒加载（Chrome，等几秒就来）和没实现
            // （微信，永远不来）报的是同一个错误码，只有「观察若干次」才分得开。
            // 结论由 AXRetryPolicy 给，日志里那条「AX 判定」负责说清楚。
            case -25212: return "该 app 没有可读的焦点元素（-25212 noValue）"
            default: return "AXError \(focusError.rawValue)"
            }
        }
    }

    /// 采一次。`startedAt` 传触发时刻，用来算真实延迟（含排队）。
    /// 重试预算由 `AXRetryPolicy` 按 app 的观察记录给——见那里的说明：
    /// 懒加载的 app 值得等几秒，没实现 AX 的 app 一秒都不该等。
    static func read(
        startedAt: CFAbsoluteTime,
        retries: Int = AXRetryPolicy.lazyBudget.retries,
        retryDelay: TimeInterval = AXRetryPolicy.lazyBudget.delay
    ) -> Capture {
        let focus = AXRead.focusedElement(retries: retries, retryDelay: retryDelay)
        guard let element = focus.element else {
            return Capture(
                focusError: focus.error,
                latencyMS: elapsed(since: startedAt),
                attempts: focus.attempts,
                route: focus.route
            )
        }

        let (pid, bundleID, appName) = AXRead.appInfo(for: element)
        if let pid { AXAccess.applyTimeout(pid: pid) }

        // 读法不止一条，而且它们**不等价**：`AXSelectedText` 在 Chromium 系会把
        // 段内软换行拍平（实测飞书 220→211）。所以拿选区范围长度当标尺挑一条，
        // 并把「少没少」如实记下来交给 Engine（它决定要不要走 ⌘C 兜底）。
        let selected = AXRead.selectedText(element)
        var text = selected.value
        var readRoute: SelectionReadRoute? = selected.value == nil ? nil : .selectedText
        var expectedUnits: Int?
        var missingUnits = 0
        var readSummary: String?

        if let primary = selected.value, !primary.isEmpty {
            var candidates = [SelectionReadCandidate(route: .selectedText, text: primary)]
            let range = AXRead.selectedRange(element)
            expectedUnits = range?.length

            // 更贵的两条（各一次同步 IPC）只在**范围说这次读少了**的时候才问。
            // 长度对得上就不问——那说明这条读法没丢东西，没必要为它多花时间。
            if let range, range.length > primary.utf16.count {
                if let alt = AXRead.stringForRange(element, range).value, !alt.isEmpty {
                    candidates.append(SelectionReadCandidate(route: .stringForRange, text: alt))
                }
                if let alt = AXRead.stringForTextMarkerRange(element).value, !alt.isEmpty {
                    candidates.append(SelectionReadCandidate(route: .textMarker, text: alt))
                }
            }

            if let decision = SelectionReadChoice.decide(
                candidates: candidates, selectedRangeLength: range?.length
            ) {
                text = decision.chosen.text
                readRoute = decision.chosen.route
                missingUnits = decision.missingUnits
                readSummary = decision.summary(candidates)
            }
        }

        return Capture(
            text: text,
            bundleID: bundleID,
            appName: appName,
            role: AXRead.role(of: element),
            latencyMS: elapsed(since: startedAt),
            attempts: focus.attempts,
            route: focus.route,
            // 同一个元素上再问两三个属性（role / AXSelectedText / AXSelectedTextRange），
            // 实测都在亚毫秒量级，而且这条路本来就跑在专用串行队列上。
            // 它是兜底闸门唯一的依据，宁可多问一句，也不能拿 ⌘C 去赌。
            editable: AXRead.looksEditable(element),
            readRoute: readRoute,
            expectedUnits: expectedUnits,
            missingUnits: missingUnits,
            readSummary: readSummary
        )
    }

    private static func elapsed(since start: CFAbsoluteTime) -> Double {
        (CFAbsoluteTimeGetCurrent() - start) * 1000
    }
}
