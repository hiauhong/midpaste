import XCTest
@testable import MidPasteCore

final class PasteDecisionTests: XCTestCase {
    func testTextRolesPaste() {
        for role in ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"] {
            XCTAssertTrue(PasteDecision.shouldPaste(role: role), role)
        }
    }

    func testNilRoleDoesNotPasteOnRoleAlone() {
        XCTAssertFalse(PasteDecision.shouldPaste(role: nil))
    }

    func testClickOwnedRolesAreNeverStolenEvenWithEditableFocus() {
        for role in ["AXLink", "AXButton", "AXTab", "AXCheckBox", "AXMenuItem"] {
            // 浏览器手势（新标签打开链接、关闭标签页）必须留着
            XCTAssertFalse(
                PasteDecision.shouldPaste(cursorRole: role, focusedEditable: { true }),
                role
            )
        }
    }

    /// web / Electron 在输入框上也报 AXGroup；早先的窄白名单会把中键直接拒掉。
    func testGroupCursorWithEditableFocusPastes() {
        XCTAssertTrue(
            PasteDecision.shouldPaste(cursorRole: "AXGroup", focusedEditable: { true })
        )
    }

    /// AX 树说不清的 app（kitty、微信）：故意的一次点击应该赢。
    /// 拒绝才是让中键看起来坏掉的原因，而 X11 就是往指针处贴。
    func testUnknowableFocusDefersToTheDeliberateClick() {
        XCTAssertTrue(
            PasteDecision.shouldPaste(cursorRole: "AXGroup", focusedEditable: { nil })
        )
        XCTAssertTrue(
            PasteDecision.shouldPaste(cursorRole: nil, focusedEditable: { nil })
        )
    }

    func testDefinitelyNotEditableIsRefused() {
        XCTAssertFalse(
            PasteDecision.shouldPaste(cursorRole: "AXGroup", focusedEditable: { false })
        )
        XCTAssertFalse(
            PasteDecision.shouldPaste(cursorRole: nil, focusedEditable: { false })
        )
    }

    func testEditableFocusWinsWhenCursorReportsNothing() {
        XCTAssertTrue(
            PasteDecision.shouldPaste(cursorRole: nil, focusedEditable: { true })
        )
    }

    // MARK: - 角色链（Chrome 书签那个 bug 的回归防线）

    /// **实测（macOS 27.0）：Chrome 书签在命中测试里最深层报的是 `AXGroup`**，
    /// 而真正要用中键的那个按钮是它的祖先。只看最深一层的话，`AXGroup` 既不文本、
    /// 也不在「自己要用中键」的名单里 → 回落到焦点元素 → 焦点在输入框就粘贴了。
    /// 用户的症状正是「在书签上按中键被当成粘贴，开不了新标签页」。
    func testChromeBookmarkIsNotStolenEvenThoughTheDeepestRoleIsAGroup() {
        XCTAssertFalse(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXGroup", "AXGroup", "AXButton"],
                focusedEditable: { true }
            ),
            "祖先里有按钮：中键要留给它，不能粘贴"
        )
        XCTAssertFalse(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXGroup", "AXLink"],
                focusedEditable: { true }
            ),
            "祖先里有链接：中键要用来开新标签页"
        )
    }

    /// **实测（macOS 27.0，2026-10-04）：bilibili 搜索结果页的封面**，命中链是
    /// `AXImage ← AXGroup ← AXGroup ← AXGroup ← AXLink ← …`——链接在**第 5 层**。
    /// `AXRead.rolesAtCursor` 原来只爬 4 层，于是这条链在门禁眼里只是「一堆 AXGroup」，
    /// 中键被当成粘贴。用户报的正是这个：「b 站搜索界面点封面中键会触发粘贴，
    /// 而不是新标签页」。
    ///
    /// 这条测试同时钉住两件事：①只要链里带来了那层 `AXLink`，判定就必须放行；
    /// ②**只截到第 4 层时判定会粘贴**——那就是旧默认深度的行为，深度就是根因。
    /// 爬链深度由 `AXRead.rolesAtCursor(upTo: 6)` 保证（真机量过：0.75ms/次）。
    func testBilibiliSearchCoverLinkInAncestorsIsNotStolen() {
        let measured = ["AXImage", "AXGroup", "AXGroup", "AXGroup", "AXLink", "AXGroup"]
        XCTAssertFalse(
            PasteDecision.shouldPaste(cursorRoles: measured, focusedEditable: { true }),
            "封面外面套着链接：中键要用来开新标签页，不能被粘贴抢走"
        )
        XCTAssertTrue(
            PasteDecision.shouldPaste(
                cursorRoles: Array(measured.prefix(4)), focusedEditable: { true }
            ),
            "这是旧默认深度下的样子——门禁看不见链接，于是粘贴（bug 现场）"
        )
    }

    /// 链上任何一层是文本控件就粘贴——命中的是最具体的那一层，文本优先。
    func testTextRoleAnywhereInTheChainPastes() {        XCTAssertTrue(
            PasteDecision.shouldPaste(cursorRoles: ["AXTextField"], focusedEditable: { false })
        )
        XCTAssertTrue(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXTextArea", "AXGroup"], focusedEditable: { false }
            )
        )
    }

    /// 链上既没有文本控件、也没有「要用中键」的角色 → 照旧回落到焦点元素。
    func testChainWithoutTextOrClickOwnedRolesDefersToFocus() {
        XCTAssertTrue(
            PasteDecision.shouldPaste(cursorRoles: ["AXGroup", "AXWindow"], focusedEditable: { true })
        )
        XCTAssertFalse(
            PasteDecision.shouldPaste(cursorRoles: ["AXGroup", "AXWindow"], focusedEditable: { false })
        )
        // AX 树说不清 → 故意的点击应该赢
        XCTAssertTrue(
            PasteDecision.shouldPaste(cursorRoles: ["AXGroup"], focusedEditable: { nil })
        )
    }

    /// 空链（命中不到东西）等价于「不知道」。
    func testEmptyChainDefersToFocus() {
        XCTAssertTrue(PasteDecision.shouldPaste(cursorRoles: [], focusedEditable: { true }))
        XCTAssertFalse(PasteDecision.shouldPaste(cursorRoles: [], focusedEditable: { false }))
    }

    func testFocusedEditableIsNotProbedWhenCursorOwnsTheClick() {
        var probed = false
        _ = PasteDecision.shouldPaste(cursorRole: "AXLink") {
            probed = true
            return true
        }
        XCTAssertFalse(probed, "命中独占中键的角色时应短路，不必付出一次 AX IPC")
    }

    // MARK: - 第三条规则：光标得落在焦点元素上（YouTube 封面那个 bug）

    /// **实测（2026-10-15，macOS 27.2 / Chrome 155）：YouTube 点视频封面时，
    /// 焦点在搜索框里、光标在封面上。** 命中链只报得出一堆 `AXGroup`
    /// （搜索结果页那种封面更狠：Chrome 把那个无名的 `AXLink` 直接剪掉了，
    /// 爬到 20 层也看不见），而「焦点可写」答的是**是**——于是旧判定把内容
    /// 贴进了搜索框。用户要的是浏览器开新标签页。
    ///
    /// 判据不是「看懂光标下面是链接」（那件事在读不到的页面上做不到），而是
    /// 「你指的就是你要贴的那个东西吗」：这次问出来的答案是「不是」。
    func testCursorAwayFromFocusedInputIsNotStolen() {
        XCTAssertFalse(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXGroup", "AXGroup", "AXGroup", "AXGroup", "AXGroup", "AXGroup"],
                cursorOverFocusedElement: false,
                focusedEditable: { true }
            ),
            "光标在封面上、焦点在搜索框里：中键要留给浏览器（开新标签页）"
        )
    }

    /// 光标就在焦点输入框里（正常粘贴路径）——照旧粘贴。
    func testCursorOnFocusedInputPastes() {
        XCTAssertTrue(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXGroup"],
                cursorOverFocusedElement: true,
                focusedEditable: { true }
            )
        )
    }

    /// **不知道的时候照旧粘贴。** kitty / 微信那种 AX 树说不清的 app、或者焦点元素
    /// 没有可读 frame 时，第三条规则必须闭嘴——否则就是新造一个「中键没反应」，
    /// 而那正是这个项目最想避免的故障。
    func testUnknownCursorOverFocusFallsBackToTheDeliberateClick() {
        XCTAssertTrue(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXGroup"],
                cursorOverFocusedElement: nil,
                focusedEditable: { true }
            )
        )
        XCTAssertTrue(
            PasteDecision.shouldPaste(
                cursorRoles: [],
                cursorOverFocusedElement: nil,
                focusedEditable: { nil }
            )
        )
    }

    /// 链里看见文本控件时，第三条规则不参与——命中的是最具体的那一层。
    /// （web 里 contenteditable 报 `AXGroup`，不能因为「光标不在焦点 frame 里」就把它拒掉。）
    func testTextRoleInTheChainWinsOverTheNewRule() {
        XCTAssertTrue(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXTextField", "AXGroup"],
                cursorOverFocusedElement: false,
                focusedEditable: { true }
            )
        )
    }

    /// 「自己要用中键」的角色仍然优先否决——那条语义一个字没动。
    func testClickOwnedRoleStillVetoesUnderTheNewRule() {
        XCTAssertFalse(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXGroup", "AXLink"],
                cursorOverFocusedElement: true,
                focusedEditable: { true }
            )
        )
    }

    /// 「焦点明确不可写」依旧是拒绝，与新规则无关。
    func testNotEditableFocusStillRefused() {
        XCTAssertFalse(
            PasteDecision.shouldPaste(
                cursorRoles: ["AXGroup"],
                cursorOverFocusedElement: true,
                focusedEditable: { false }
            )
        )
    }
}
