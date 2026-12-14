import XCTest
@testable import MidPasteCore

final class ClipboardRestoreDecisionTests: XCTestCase {
    func testNothingWrittenWhenWeNeverWrote() {
        XCTAssertEqual(ClipboardRestoreDecision.decide(wroteAt: nil, now: 42), .nothingWritten)
    }

    func testRestoreWhenNobodyTouchedItSinceOurWrite() {
        XCTAssertEqual(ClipboardRestoreDecision.decide(wroteAt: 7, now: 7), .restore)
    }

    /// **最重要的一条**：写入之后别人动过，就必须放弃恢复。
    ///
    /// 这一条判错的实际后果是：用户在兜底那几十毫秒里自己复制了一段东西，
    /// 我们一把把旧内容盖回去——他刚复制的东西就没了，而且不会有任何提示。
    func testKeepUserContentWhenSomebodyElseWroteAfterUs() {
        XCTAssertEqual(
            ClipboardRestoreDecision.decide(wroteAt: 7, now: 8),
            .keepUserContent(now: 8)
        )
        // 连写好几次也算——changeCount 是单调的，只要不等于我们那次就说明有别人
        XCTAssertEqual(
            ClipboardRestoreDecision.decide(wroteAt: 7, now: 99),
            .keepUserContent(now: 99)
        )
    }

    /// 只在「完全没变」时才恢复；任何差值都按「有别人」处理。
    /// 宁可留着我们的临时内容（用户下次复制就冲掉了），也不要覆盖用户的。
    func testOnlyExactlyEqualCountsRestore() {
        for now in [6, 8, 100] {
            guard case .keepUserContent = ClipboardRestoreDecision.decide(wroteAt: 7, now: now) else {
                return XCTFail("changeCount 变了就绝不能恢复（now=\(now)）")
            }
        }
        XCTAssertEqual(ClipboardRestoreDecision.decide(wroteAt: 7, now: 7), .restore)
    }
}
