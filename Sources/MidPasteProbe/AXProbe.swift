import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MidPasteAX
import MidPasteCore

/// M0 探针的**测量包装**：把 `MidPasteAX` 的原语采成一条可落盘的记录。
///
/// AX 原语本身在 `MidPasteAX`（探针和产品共用）。这里只负责「怎么采、采什么」。
enum AXProbe {
    /// 对「当前焦点元素」的一次采样。所有字段都是**测量结果**，
    /// 不是断言——探针的价值就在于如实记录它有多不可靠。
    struct Snapshot {
        var trigger: String = "mouse"
        var pid: pid_t?
        var bundleID: String?
        var appName: String?

        /// 拿不到焦点元素时的 AXError（-25211 无权限 / -25204 目标无响应）
        var focusError: AXError?

        var role: String?
        /// 光标下方那个元素的角色。**这是中键门禁的输入**，也是
        /// `PasteDecision` 说它「很弱」的那份证据——M0 要把它量出来。
        var cursorRole: String?
        var selectedReadable = false
        var selectedText: String?
        var selectedSettable = false

        var valueReadable = false
        var value: String?

        var rangeBefore: SelectionRange?
        /// 仅在 `--write-test` 下有值
        var writeVerdict: AXWriteVerdict?

        /// 从鼠标抬起（或按键）到 AX 答完的耗时——去抖窗口该设多大看它。
        var latencyMS: Double = 0

        /// 内部用，不写进 NDJSON。
        var element: AXUIElement?

        var selectedLength: Int { selectedText?.count ?? 0 }

        var hasUsableSelection: Bool {
            guard let selectedText else { return false }
            return !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// 采一次。`attemptWrite` 打开时额外做**原地写回**测试
    /// （把选中的文字原样写回去，内容一个字符都不改，只看选区范围动不动）。
    static func snapshot(
        trigger: String,
        attemptWrite: Bool,
        startedAt: CFAbsoluteTime,
        cursor: CGPoint? = nil
    ) -> Snapshot {
        var snap = Snapshot(trigger: trigger)

        if let cursor {
            snap.cursorRole = AXRead.roleAtCursor(cursor)
        }

        let focus = AXRead.focusedElement()
        guard let element = focus.element else {
            snap.focusError = focus.error
            snap.latencyMS = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000
            return snap
        }
        snap.element = element

        let (pid, bundleID, appName) = AXRead.appInfo(for: element)
        snap.pid = pid
        snap.bundleID = bundleID
        snap.appName = appName
        if let pid { AXAccess.applyTimeout(pid: pid) }

        snap.role = AXRead.role(of: element)

        let selected = AXRead.selectedText(element)
        snap.selectedReadable = selected.readable
        snap.selectedText = selected.value

        let value = AXRead.value(element)
        snap.valueReadable = value.readable
        snap.value = value.value

        snap.rangeBefore = AXRead.selectedRange(element)
        snap.selectedSettable = AXRead.isSelectedTextSettable(element)

        if attemptWrite, let text = selected.value, !text.isEmpty {
            snap.writeVerdict = AXWrite.inPlaceWriteTest(
                element, sameText: text, rangeBefore: snap.rangeBefore
            )
        }

        snap.latencyMS = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000
        return snap
    }

    static var isTrusted: Bool { AXAccess.isTrusted }
    @discardableResult
    static func promptForTrust() -> Bool { AXAccess.promptForTrust() }
    static func roleAtCursor(_ point: CGPoint) -> String? { AXRead.roleAtCursor(point) }
    static func focusedEditable() -> Bool? { AXRead.focusedEditable() }
    /// 门禁要的两条焦点事实——**跟产品问同一份**，否则探针报的判定会和产品不一致
    /// （探针是量具，量具说谎比没有更糟）。
    static func focusedFacts(at point: CGPoint) -> AXFocusFacts {
        AXRead.focusedFacts(at: point, retries: 0)
    }
}
