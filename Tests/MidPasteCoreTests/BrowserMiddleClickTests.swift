import XCTest
@testable import MidPasteCore

/// 浏览器里的中键：**落在链接 / 封面上时不粘贴，但必须放行**，让 Chrome 开新标签页。
///
/// 背景：2026-10-20 曾经把这一下从「放行」改成「吞掉」，理由是「有内容要贴时不该
/// 开新标签页」。真机上这条规则的副作用是：只要缓冲区里还有上次选中的字，中键点
/// 任何链接都毫无反应——用户 2026-10-30 报的正是「Chrome 里中键开不了新标签页」。
/// 于是改成：门禁不接管就**原样放行**，贴不贴仍由 `PasteDecision` 决定。
///
/// 这几条测试钉的是「不粘贴」那位，同时钉住「也别吞」——两个都是用户能直接看见的行为。
final class BrowserMiddleClickTests: XCTestCase {
    private let now: TimeInterval = 1_000_000

    private func facts(
        roles: [String],
        editable: Bool? = nil,
        overFocus: Bool? = nil,
        bundleID: String? = "com.google.Chrome"
    ) -> MiddleClickGate.Facts {
        MiddleClickGate.Facts(
            cursorRoles: roles,
            editable: editable,
            cursorOverFocusedElement: overFocus,
            bundleID: bundleID,
            at: now
        )
    }

    // MARK: - 链接 / 封面：放行，让浏览器开新标签页

    func testLinkInBrowserPassesThroughSoChromeCanOpenANewTab() {
        // 真机日志（2026-10-30 20:58:28）：`光标链=AXStaticText ← AXGroup ← AXLink ← …`
        // `焦点可写=是 光标在焦点元素上=是`——旧代码在这一行之后走了 `.swallow(.browserLink)`。
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: "hello",
                facts: facts(roles: ["AXStaticText", "AXLink"], editable: true, overFocus: true),
                now: now
            ),
            .passThrough(.gateDeclined)
        )
    }

    func testLinkDeepInBookmarkBarChainPassesThrough() {
        // Chrome 书签：最深一层是 AXGroup，AXLink 在祖先里（真机链）
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: "hello",
                facts: facts(roles: ["AXGroup", "AXGroup", "AXLink"], editable: true, overFocus: false),
                now: now
            ),
            .passThrough(.gateDeclined)
        )
    }

    func testPrunedCoverLinkPassesThrough() {
        // YouTube 封面：链接被 Chrome 从 AX 树里剪掉，链上只有 AXGroup，
        // 靠「光标不在焦点元素上」认出来（overFocus == false）
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: "hello",
                facts: facts(roles: ["AXGroup", "AXGroup", "AXWebArea"], editable: true, overFocus: false),
                now: now
            ),
            .passThrough(.gateDeclined)
        )
    }

    func testBlankAreaInBrowserPassesThrough() {
        // 页面空白：Chrome 的中键在这儿本来也不做事
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: "hello",
                facts: facts(roles: ["AXWebArea"], editable: false, overFocus: false),
                now: now
            ),
            .passThrough(.gateDeclined)
        )
    }

    /// 用户 2026-10-30 报的那一段日志：书签 / 工具条的角色链里既没有 AXLink，
    /// 也不在焦点元素上。旧代码按「认不出链接但光标不在焦点上」吞掉，于是
    /// 中键在书签栏、标签栏上都没反应。现在一律放行。
    func testToolbarChainPassesThrough() {
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: "hello",
                facts: facts(
                    roles: ["AXToolbar", "AXGroup", "AXGroup", "AXGroup"],
                    editable: true, overFocus: false
                ),
                now: now
            ),
            .passThrough(.gateDeclined)
        )
    }

    // MARK: - 浏览器自己要用中键的地方

    func testTabInBrowserPassesThroughSoMiddleClickCanCloseTabs() {
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: "hello",
                facts: facts(roles: ["AXTab"], editable: true, overFocus: false),
                now: now
            ),
            .passThrough(.gateDeclined)
        )
    }

    func testButtonInBrowserPassesThrough() {
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: "hello",
                facts: facts(roles: ["AXButton"], editable: true, overFocus: false),
                now: now
            ),
            .passThrough(.gateDeclined)
        )
    }

    // MARK: - 输入框里照旧粘贴

    func testTextFieldInBrowserStillPastes() {
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: "hello",
                facts: facts(roles: ["AXTextField"], editable: true, overFocus: true),
                now: now
            ),
            .paste(text: "hello")
        )
    }

    // MARK: - 降级方向

    /// 缓冲为空时，中键是纯浏览动作（点链接开新标签页），绝不能吞。
    func testEmptyBufferStillPassesThroughEvenOverALinkInBrowser() {
        XCTAssertEqual(
            MiddleClickGate.decide(
                latest: nil,
                facts: facts(roles: ["AXLink"], editable: true, overFocus: false),
                now: now
            ),
            .passThrough(.emptyBuffer)
        )
    }

    /// 缓存过期 → 事实全退化成「不知道」，于是尝试粘贴。降级方向是「宁可多贴一次」。
    func testStaleFactsFallBackToPaste() {
        let stale = MiddleClickGate.Facts(
            cursorRoles: ["AXLink"], editable: true, cursorOverFocusedElement: false,
            bundleID: "com.google.Chrome", at: now - 5
        )
        XCTAssertEqual(
            MiddleClickGate.decide(latest: "hello", facts: stale, now: now),
            .paste(text: "hello")
        )
    }

    /// 浏览器判定已经不参与门禁了；bundle id 缺不缺都不影响「链接不粘贴、放行」。
    func testLinkPassesThroughRegardlessOfBundleID() {
        for bundleID in ["com.google.Chrome", "com.apple.finder", nil] as [String?] {
            XCTAssertEqual(
                MiddleClickGate.decide(
                    latest: "hello",
                    facts: facts(roles: ["AXLink"], editable: true, overFocus: false, bundleID: bundleID),
                    now: now
                ),
                .passThrough(.gateDeclined),
                "bundleID=\(bundleID ?? "nil") 时链接都该放行"
            )
        }
    }
}
