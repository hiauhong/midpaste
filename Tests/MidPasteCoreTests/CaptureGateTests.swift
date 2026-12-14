import XCTest
@testable import MidPasteCore

final class CaptureGateTests: XCTestCase {
    func testFiresOnlyAfterDebounceElapses() {
        var gate = CaptureGate(debounce: 0.2)
        gate.mouseUp(at: 10.0)
        XCTAssertFalse(gate.shouldFire(at: 10.19))
        XCTAssertTrue(gate.shouldFire(at: 10.20))
        // 只响一次
        XCTAssertFalse(gate.shouldFire(at: 10.30))
    }

    /// 双击选词：第一次抬起时词还没选中，必须合并到第二次之后再查。
    func testTrailingDebounceCoalescesDoubleClick() {
        var gate = CaptureGate(debounce: 0.2)
        gate.mouseUp(at: 0.00)
        gate.mouseUp(at: 0.15)   // 双击的第二下

        XCTAssertFalse(gate.shouldFire(at: 0.20), "第一次抬起排定的时刻应已被推后")
        XCTAssertTrue(gate.shouldFire(at: 0.35))
    }

    func testNoPendingMeansNoFire() {
        var gate = CaptureGate(debounce: 0.2)
        XCTAssertFalse(gate.shouldFire(at: 100))
        XCTAssertFalse(gate.shouldFire(at: 200))
    }

    func testZeroDebounceFiresImmediately() {
        var gate = CaptureGate(debounce: 0)
        gate.mouseUp(at: 5.0)
        XCTAssertTrue(gate.shouldFire(at: 5.0))
    }

    func testKeyboardSelectionPassesThroughAndClearsPendingMouseUp() {
        var gate = CaptureGate(debounce: 0.2)
        gate.mouseUp(at: 1.0)
        XCTAssertTrue(gate.keyboardSelection(at: 1.05))
        // 键盘选区刚放行，紧接着那次抬起不该再触发一遍
        XCTAssertFalse(gate.hasPending)
        XCTAssertFalse(gate.shouldFire(at: 1.5))
    }

    func testCancelDropsPending() {
        var gate = CaptureGate(debounce: 0.2)
        gate.mouseUp(at: 1.0)
        gate.cancel()
        XCTAssertFalse(gate.hasPending)
        XCTAssertFalse(gate.shouldFire(at: 9.0))
    }

    func testNegativeDebounceIsClamped() {
        var gate = CaptureGate(debounce: -5)
        gate.mouseUp(at: 1.0)
        XCTAssertTrue(gate.shouldFire(at: 1.0))
    }
}
