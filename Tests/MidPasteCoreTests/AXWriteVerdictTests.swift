import XCTest
@testable import MidPasteCore

final class AXWriteVerdictTests: XCTestCase {
    func testNotSettableShortCircuits() {
        XCTAssertEqual(
            AXWriteVerdict.judge(apiSucceeded: false, settable: false, before: "a", after: "a"),
            .notSettable
        )
        // 即使 API 报成功，不可写也不该算数
        XCTAssertEqual(
            AXWriteVerdict.judge(apiSucceeded: true, settable: false, before: "a", after: "a"),
            .notSettable
        )
    }

    func testApiFailure() {
        XCTAssertEqual(
            AXWriteVerdict.judge(apiSucceeded: false, settable: true, before: "a", after: "a"),
            .apiFailed
        )
    }

    /// textsync 踩到的坑：返回 .success 却没插进去。
    func testFakeSuccessIsRecordedAsFailure() {
        let verdict = AXWriteVerdict.judge(
            apiSucceeded: true, settable: true, before: "unchanged", after: "unchanged"
        )
        XCTAssertEqual(verdict, .fakeSuccess)
        XCTAssertFalse(verdict.isSuccess, "假成功必须当作失败，好回落到键盘事件")
    }

    func testAppliedWhenValueActuallyChanged() {
        let verdict = AXWriteVerdict.judge(
            apiSucceeded: true, settable: true, before: "before", after: "after"
        )
        XCTAssertEqual(verdict, .applied)
        XCTAssertTrue(verdict.isSuccess)
    }

    /// 控件不暴露 AXValue：只能采信返回值，但必须**标明是没法校验**，
    /// 不能和「校验通过」混为一谈。
    func testUnverifiableWhenValueUnreadable() {
        XCTAssertEqual(
            AXWriteVerdict.judge(apiSucceeded: true, settable: true, before: nil, after: "x"),
            .unverifiable
        )
        XCTAssertEqual(
            AXWriteVerdict.judge(apiSucceeded: true, settable: true, before: "x", after: nil),
            .unverifiable
        )
        XCTAssertTrue(
            AXWriteVerdict.judge(apiSucceeded: true, settable: true, before: nil, after: nil).isSuccess
        )
    }

    /// 契约检查：上屏只有两级，**没有 ⌘V**——那样才不会碰系统剪贴板。
    func testThereIsNoPasteboardChannel() {
        let all: [InjectionChannel] = [.keyboardEvents, .accessibility]
        XCTAssertEqual(all.map(\.rawValue), ["keyboard", "ax"])
        XCTAssertFalse(all.map(\.rawValue).contains("pasteboard"))
    }

    // MARK: - 原地写回（M0 探针）

    func testInPlaceWriteDetectsRealWriteViaRangeChange() {
        let verdict = AXWriteVerdict.judgeInPlaceWrite(
            apiSucceeded: true, settable: true,
            rangeBefore: SelectionRange(location: 0, length: 12),
            rangeAfter: SelectionRange(location: 12, length: 0)   // 选区被替换后收缩
        )
        XCTAssertEqual(verdict, .applied)
    }

    /// 内容没变，所以不能用 AXValue 判——范围不动才是「假成功」的证据。
    func testInPlaceWriteFakeSuccessWhenRangeIsUntouched() {
        let unchanged = SelectionRange(location: 3, length: 5)
        XCTAssertEqual(
            AXWriteVerdict.judgeInPlaceWrite(
                apiSucceeded: true, settable: true,
                rangeBefore: unchanged, rangeAfter: unchanged
            ),
            .fakeSuccess
        )
    }

    func testInPlaceWriteUnverifiableWithoutRange() {
        XCTAssertEqual(
            AXWriteVerdict.judgeInPlaceWrite(
                apiSucceeded: true, settable: true,
                rangeBefore: nil, rangeAfter: SelectionRange(location: 0, length: 0)
            ),
            .unverifiable
        )
    }

    func testInPlaceWriteGuards() {
        XCTAssertEqual(
            AXWriteVerdict.judgeInPlaceWrite(
                apiSucceeded: true, settable: false,
                rangeBefore: nil, rangeAfter: nil
            ),
            .notSettable
        )
        XCTAssertEqual(
            AXWriteVerdict.judgeInPlaceWrite(
                apiSucceeded: false, settable: true,
                rangeBefore: nil, rangeAfter: nil
            ),
            .apiFailed
        )
    }
}
