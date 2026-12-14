import XCTest
@testable import MidPasteCore

final class InjectionPlannerTests: XCTestCase {
    func testEditableFocusTriesKeyboardFirstThenAX() {
        XCTAssertEqual(
            InjectionPlanner.plan(focusFound: true, editable: true),
            .attempt([.keyboardEvents, .accessibility])
        )
    }

    /// 别把顺序反过来：AX 直写常「假装接受」（textsync 实测），只能当备用。
    func testKeyboardEventsAreAlwaysFirst() {
        guard case .attempt(let channels) = InjectionPlanner.plan(focusFound: true, editable: nil) else {
            return XCTFail("应当尝试上屏")
        }
        XCTAssertEqual(channels.first, .keyboardEvents)
    }

    func testDefinitelyNotEditableIsRefused() {
        XCTAssertEqual(
            InjectionPlanner.plan(focusFound: true, editable: false),
            .refuse(.focusIsNotEditable)
        )
    }

    /// AX 树说不清的 app（kitty / 微信）：故意的点击应该赢。
    func testUnknowableFocusStillAttempts() {
        XCTAssertEqual(
            InjectionPlanner.plan(focusFound: true, editable: nil),
            .attempt([.keyboardEvents, .accessibility])
        )
    }

    /// 拿不到焦点元素时不能整条拒绝——那会让功能在那些 app 里直接不可用。
    /// 但 AX 直写没有目标可写，所以只剩键盘事件一条路。
    func testNoFocusElementFallsBackToKeyboardOnly() {
        XCTAssertEqual(
            InjectionPlanner.plan(focusFound: false, editable: nil),
            .attempt([.keyboardEvents])
        )
        // 焦点都没有，"editable" 无意义
        XCTAssertEqual(
            InjectionPlanner.plan(focusFound: false, editable: false),
            .attempt([.keyboardEvents])
        )
    }

    // MARK: - finalize

    func testFinalizePicksTheFirstSuccess() {
        let outcome = InjectionPlanner.finalize([
            (.keyboardEvents, .failed),
            (.accessibility, .succeeded),
        ])
        XCTAssertEqual(outcome, .done(.accessibility))
    }

    func testFinalizePrefersKeyboardWhenItWorks() {
        let outcome = InjectionPlanner.finalize([
            (.keyboardEvents, .succeeded),
            (.accessibility, .succeeded),
        ])
        XCTAssertEqual(outcome, .done(.keyboardEvents))
    }

    /// `unverifiable` 算成功（控件不暴露 AXValue，只能采信返回值），
    /// 而且必须和 `AXWriteVerdict.isSuccess` 保持一致——否则会「明明贴上去了却报失败」。
    func testUnverifiableCountsAsSuccessButIsLabelled() {
        XCTAssertEqual(
            InjectionPlanner.finalize([(.keyboardEvents, .failed), (.accessibility, .unverifiable)]),
            .done(.accessibility)
        )
        XCTAssertTrue(InjectionPlanner.StepResult.unverifiable.isSuccess)
        XCTAssertEqual(
            InjectionPlanner.StepResult.unverifiable.isSuccess,
            AXWriteVerdict.unverifiable.isSuccess
        )
    }

    func testOnlySuccessAndUnverifiableAreSuccesses() {
        XCTAssertTrue(InjectionPlanner.StepResult.succeeded.isSuccess)
        XCTAssertFalse(InjectionPlanner.StepResult.failed.isSuccess)
    }

    func testFinalizeReportsWhyItFailed() {
        let outcome = InjectionPlanner.finalize([
            (.keyboardEvents, .failed),
            (.accessibility, .failed),
        ])
        guard case .failed(let reason) = outcome else { return XCTFail("应当是失败") }
        XCTAssertTrue(reason.contains("keyboard"), reason)
        XCTAssertTrue(reason.contains("ax"), reason)
    }

    func testFinalizeOnEmptyAttempts() {
        XCTAssertEqual(InjectionPlanner.finalize([]), .failed(reason: "没有任何可用通道"))
    }

    // MARK: - 判读映射

    func testStepResultMapping() {
        XCTAssertEqual(InjectionPlanner.stepResult(for: .applied), .succeeded)
        XCTAssertEqual(InjectionPlanner.stepResult(for: .unverifiable), .unverifiable)
        // 假成功与失败同类——绝不能停下来说「贴好了」
        XCTAssertEqual(InjectionPlanner.stepResult(for: .fakeSuccess), .failed)
        XCTAssertEqual(InjectionPlanner.stepResult(for: .apiFailed), .failed)
        XCTAssertEqual(InjectionPlanner.stepResult(for: .notSettable), .failed)
    }
}
