import XCTest
@testable import MidPasteCore

final class ClipboardFallbackPolicyTests: XCTestCase {
    /// 单击放光标不可能产生选区 → **绝不能为它去动用户的剪贴板**。
    /// 这条要是错了，用户每点一下鼠标剪贴板就被快照+⌘C+恢复一遍。
    func testPlainClickDoesNotAllowFallback() {
        XCTAssertFalse(ClipboardFallbackPolicy.allowsFallback(didDrag: false, clickState: 1))
    }

    func testDragSelectAllowsFallback() {
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(didDrag: true, clickState: 1))
    }

    func testDoubleAndTripleClickAllowFallback() {
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(didDrag: false, clickState: 2))
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(didDrag: false, clickState: 3))
    }

    /// 拖拽过的双击（拖到一半又点了一下）也算——`didDrag` 已经是充分条件。
    func testDragWinsRegardlessOfClickState() {
        for state in [1, 2, 3] {
            XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(didDrag: true, clickState: state))
        }
    }

    /// 系统给的 clickState 理论上从 1 开始；真收到 0 时不要当成连击。
    func testZeroClickStateIsNotTreatedAsMultiClick() {
        XCTAssertFalse(ClipboardFallbackPolicy.allowsFallback(didDrag: false, clickState: 0))
    }

    // MARK: - 长按（微信那个 bug 的回归防线）

    /// **按住不动很久是长按，不是选中文字。** 微信长按消息会弹菜单，而菜单里的
    /// 「复制」多半绑在 ⌘C 上——我合成的那一下会把它触发并把菜单关掉，用户就选不中了。
    func testStationaryLongPressDoesNotFallBack() {
        XCTAssertFalse(
            ClipboardFallbackPolicy.allowsFallback(
                didDrag: false, clickState: 1, heldSeconds: ClipboardFallbackPolicy.longPressSeconds
            )
        )
        XCTAssertFalse(
            ClipboardFallbackPolicy.allowsFallback(didDrag: false, clickState: 1, heldSeconds: 3.0),
            "按住三秒不动，绝不可能是「划选了一段文字」"
        )
    }

    /// **「动过」不等于「划选」**：长按时手抖一两像素会产生拖拽事件，
    /// 但那就不是一次划选。实测微信长按就是这种情况——它导致长按被误判、⌘C 把菜单关掉。
    func testTinyTremorIsNotADrag() {
        XCTAssertFalse(ClipboardFallbackPolicy.isDrag(distancePoints: 0))
        XCTAssertFalse(ClipboardFallbackPolicy.isDrag(distancePoints: 1.5))
        XCTAssertFalse(
            ClipboardFallbackPolicy.isDrag(distancePoints: ClipboardFallbackPolicy.dragThresholdPoints - 0.01)
        )
    }

    func testRealMovementIsADrag() {
        XCTAssertTrue(
            ClipboardFallbackPolicy.isDrag(distancePoints: ClipboardFallbackPolicy.dragThresholdPoints)
        )
        XCTAssertTrue(ClipboardFallbackPolicy.isDrag(distancePoints: 80))
    }

    /// 合起来看：微信长按 = 几乎没移动 + 按得久 → 什么都不做。
    func testWeChatLongPressShapeIsRejected() {
        let distance = 1.2                      // 实测手抖量级
        let held = 0.76                         // 实测长按时长
        XCTAssertFalse(ClipboardFallbackPolicy.allowsFallback(
            didDrag: ClipboardFallbackPolicy.isDrag(distancePoints: distance),
            clickState: 0,                      // 实测微信长按报 clickState=0
            heldSeconds: held
        ))
    }

    /// 合起来看：真划选 = 移动够 + 按得短 → 照旧兜底。
    func testRealDragSelectShapeIsAccepted() {
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(
            didDrag: ClipboardFallbackPolicy.isDrag(distancePoints: 60),
            clickState: 1, heldSeconds: 0.09     // 实测真划选的按住时长
        ))
    }

    /// **拖拽优先**：精细划选经常拖上一两秒，不能因为按得久就不兜底。
    func testSlowDragStillFallsBack() {
        XCTAssertTrue(
            ClipboardFallbackPolicy.allowsFallback(didDrag: true, clickState: 1, heldSeconds: 3.0)
        )
    }

    /// 快到阈值的边界。
    func testJustUnderTheLongPressThresholdStillFallsBackIfMultiClick() {
        XCTAssertTrue(
            ClipboardFallbackPolicy.allowsFallback(
                didDrag: false, clickState: 2,
                heldSeconds: ClipboardFallbackPolicy.longPressSeconds - 0.01
            )
        )
        XCTAssertFalse(
            ClipboardFallbackPolicy.allowsFallback(
                didDrag: false, clickState: 2,
                heldSeconds: ClipboardFallbackPolicy.longPressSeconds + 0.01
            )
        )
    }

    // MARK: - 第二道闸门（2026-10-05「双击 Finder 有滴水声」的回归防线）

    /// **Finder 双击文件夹的形状**：手势闸门放行（clickState=2），但焦点元素
    /// 明确不是文本上下文（真机实测 role=`AXList`，无 `AXSelectedText`/`Range`）
    /// → 绝不能合成 ⌘C，那一下会被 Finder 当成没人接收的按键，响系统提示音。
    func testFinderDoubleClickShapeIsRejected() {
        XCTAssertFalse(
            ClipboardFallbackPolicy.allowsFallback(elementFound: true, editable: false)
        )
    }

    /// 两道闸门合起来看：双击（手势放行）+ Finder（AX 否决）→ 不兜底。
    /// 这个组合就是用户报的那个 bug，钉在这里。
    func testDoubleClickInFinderIsRejectedByBothGates() {
        let gestureAllows = ClipboardFallbackPolicy.allowsFallback(didDrag: false, clickState: 2)
        let axAllows = ClipboardFallbackPolicy.allowsFallback(elementFound: true, editable: false)
        XCTAssertTrue(gestureAllows, "双击在手势闸门里本来就该放行——它确实可能选中文字")
        XCTAssertFalse(axAllows, "但在 Finder 里它没有文字可选，闸门必须否决")
        XCTAssertFalse(gestureAllows && axAllows)
    }

    /// 在 Finder 里拖拽（框选图标）也是同一个形状：一样不该去动剪贴板。
    func testDragInFinderIsAlsoRejected() {
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(didDrag: true, clickState: 1))
        XCTAssertFalse(
            ClipboardFallbackPolicy.allowsFallback(elementFound: true, editable: false)
        )
    }

    /// **失明 app（微信 / kitty）的兜底不能因为这道闸门被关掉**——它们连焦点元素
    /// 都拿不到，那是「说不清」，不是「明确不是文本上下文」。
    func testBlindAppStillFallsBack() {
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(elementFound: false, editable: nil))
        // 元素没拿到时，就算别处报了个 false 也不算数：它没有资格否认
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(elementFound: false, editable: false))
    }

    /// 文本控件里 AX 读不到文字（兜底的老本行）→ 照旧兜底。
    func testTextControlStillFallsBack() {
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(elementFound: true, editable: true))
    }

    /// 元素拿到了、能力探测却答不出（`role` 读不到）→ **放行**：
    /// 拒绝才是让功能看起来坏掉的原因（同 `PasteDecision` 对 nil 的处理）。
    func testUnknownEditableIsAllowed() {
        XCTAssertTrue(ClipboardFallbackPolicy.allowsFallback(elementFound: true, editable: nil))
    }

    /// 合起来看：微信里真划选仍要兜底（手势 ✅ + AX 说不出 ❌ 不成立）。
    func testWeChatDragSelectStillFallsBack() {
        let gestureAllows = ClipboardFallbackPolicy.allowsFallback(
            didDrag: true, clickState: 1, heldSeconds: 0.09
        )
        let axAllows = ClipboardFallbackPolicy.allowsFallback(elementFound: false, editable: nil)
        XCTAssertTrue(gestureAllows && axAllows)
    }
}
