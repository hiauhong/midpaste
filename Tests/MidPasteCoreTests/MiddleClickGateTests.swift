import XCTest
@testable import MidPasteCore

final class MiddleClickGateTests: XCTestCase {
    private let now: TimeInterval = 1_000_000

    private func fresh(role: String? = nil, editable: Bool? = nil) -> MiddleClickGate.Facts {
        MiddleClickGate.Facts(cursorRole: role, editable: editable, at: now)
    }

    // MARK: - 规则 1：缓冲为空必须放行

    func testEmptyBufferAlwaysPassesThrough() {
        XCTAssertEqual(
            MiddleClickGate.decide(latest: nil, facts: fresh(role: "AXTextArea"), now: now),
            .passThrough(.emptyBuffer)
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "", facts: fresh(role: "AXTextArea"), now: now),
            .passThrough(.emptyBuffer)
        )
    }

    /// 没东西可贴却吞掉中键 = 浏览器里点链接没反应。这条绝不能错。
    func testEmptyBufferPassesThroughEvenOverATextField() {
        guard case .passThrough(.emptyBuffer) =
            MiddleClickGate.decide(latest: nil, facts: fresh(role: "AXTextField"), now: now)
        else { return XCTFail("缓冲为空必须放行") }
    }

    // MARK: - 规则 2：缓存过期 / 从未刷新 → 当成「不知道」→ 尝试粘贴

    /// 最重要的一条：从没刷新过时不能「拒绝」。
    /// 否则装上之后的**第一次**中键会毫无反应，而这正是「它就是不好用」的第一印象。
    func testNeverRefreshedFactsStillPaste() {
        let never = MiddleClickGate.Facts()   // at == 0
        XCTAssertFalse(never.isFresh(now: now))
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "hello", facts: never, now: now),
            .paste(text: "hello")
        )
    }

    func testStaleFactsDegradeToUnknownAndPaste() {
        // 一个「明确不可编辑」的缓存，过期后不该继续否决
        let stale = MiddleClickGate.Facts(cursorRole: "AXButton", editable: false, at: now - 5)
        XCTAssertFalse(stale.isFresh(now: now))
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "hello", facts: stale, now: now),
            .paste(text: "hello")
        )
    }

    func testFactsJustInsideAndOutsideTTL() {
        let inside = MiddleClickGate.Facts(cursorRole: "AXLink", editable: true, at: now - 1.9)
        XCTAssertTrue(inside.isFresh(now: now))
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: inside, now: now),
            .passThrough(.gateDeclined),
            "缓存还新鲜时，AXLink 仍然要否决"
        )

        let outside = MiddleClickGate.Facts(cursorRole: "AXLink", editable: true, at: now - 2.1)
        XCTAssertFalse(outside.isFresh(now: now))
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: outside, now: now),
            .paste(text: "x"),
            "缓存过期后 AXLink 的否决失效——这就是那个 2 秒窗口"
        )
    }

    // MARK: - 规则 3：新鲜事实走 PasteDecision

    func testFreshFactsUsePasteDecision() {
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: fresh(role: "AXTextArea"), now: now),
            .paste(text: "x")
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: fresh(role: "AXLink", editable: true), now: now),
            .passThrough(.gateDeclined)
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: fresh(role: "AXGroup", editable: false), now: now),
            .passThrough(.gateDeclined)
        )
    }

    /// AX 树说不清（kitty / 微信）时故意的点击应该赢。
    func testUnknowableFocusPastes() {
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: fresh(role: nil, editable: nil), now: now),
            .paste(text: "x")
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: fresh(role: "AXGroup", editable: nil), now: now),
            .paste(text: "x")
        )
    }

    /// 门禁判完不等于能上屏——那是 `Paster` 的事。这里只回答「吞不吞」。
    func testDecisionCarriesTheTextToPaste() {
        guard case .paste(let text) =
            MiddleClickGate.decide(latest: "要贴的内容", facts: fresh(role: "AXTextArea"), now: now)
        else { return XCTFail("应当粘贴") }
        XCTAssertEqual(text, "要贴的内容")
    }

    func testTTLIsTwoSeconds() {
        XCTAssertEqual(MiddleClickGate.Facts.ttl, 2.0)
    }

    // MARK: - 规则 4：光标得落在焦点元素上（2026-10-15 的 YouTube 封面 bug）

    /// 真机现场（2026-10-15，Chrome 155 / YouTube）：焦点在搜索框，光标在视频封面上。
    /// 链只报得出一堆 `AXGroup`，焦点又可写——旧规则于是把它当粘贴。
    func testCursorAwayFromFocusedElementPassesThrough() {
        let facts = MiddleClickGate.Facts(
            cursorRoles: ["AXGroup"],
            editable: true,
            cursorOverFocusedElement: false,
            at: now
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "13字符", facts: facts, now: now),
            .passThrough(.gateDeclined),
            "光标指的（封面）和焦点所在的（搜索框）不是一回事：中键要让给浏览器开新标签页"
        )
    }

    /// 反例：光标就在焦点输入框里（正常粘贴路径）——照旧粘贴。
    func testCursorOnFocusedElementStillPastes() {
        let facts = MiddleClickGate.Facts(
            cursorRoles: ["AXGroup"],
            editable: true,
            cursorOverFocusedElement: true,
            at: now
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: facts, now: now),
            .paste(text: "x")
        )
    }

    /// 「说不清」（AX 树贫瘠的 app）不能变成新的「中键没反应」。
    func testUnknownCursorOverFocusKeepsFallingBackToTheDeliberateClick() {
        let facts = MiddleClickGate.Facts(
            cursorRoles: ["AXGroup"],
            editable: true,
            cursorOverFocusedElement: nil,
            at: now
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: facts, now: now),
            .paste(text: "x")
        )
    }

    /// 缓存过期后，这条新事实和别的门禁事实一起退化成「不知道」。
    func testStaleFactsAlsoForgetCursorOverFocus() {
        let facts = MiddleClickGate.Facts(
            cursorRoles: ["AXGroup"],
            editable: true,
            cursorOverFocusedElement: false,
            at: now - 5
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "x", facts: facts, now: now),
            .paste(text: "x"),
            "过期后按「不知道」处理——降级方向仍是宁可多贴一次"
        )
    }
}
