import XCTest
@testable import MidPasteCore

final class AXRetryPolicyTests: XCTestCase {
    // MARK: - 重试预算（「有点慢」的修复）

    /// 全新的 app 先给一点点耐心——可能是懒加载，也可能压根没实现。
    func testFreshAppGetsProbationBudget() {
        XCTAssertEqual(AXRetryPolicy.budget(for: .init()), AXRetryPolicy.probationBudget)
        XCTAssertLessThan(AXRetryPolicy.probationBudget.worstCase, 0.5)
    }

    /// 一旦成功过，就说明 AX 在这个 app 上是通的（可能只是慢），值得等。
    func testAfterASuccessItGetsTheFullLazyBudget() {
        let profile = AXRetryPolicy.Profile(successes: 1)
        XCTAssertEqual(AXRetryPolicy.budget(for: profile), AXRetryPolicy.lazyBudget)
        XCTAssertGreaterThan(AXRetryPolicy.lazyBudget.worstCase, 1.0)
    }

    /// **这条是「有点慢」的修复**：连续失败够多次就判定 AX 失明，一秒都不再等。
    func testRepeatedlyBlindAppStopsWaiting() {
        var profile = AXRetryPolicy.Profile()
        for _ in 0..<AXRetryPolicy.blindAfterFailures {
            AXRetryPolicy.record(elementFound: false, text: nil, into: &profile)
        }
        XCTAssertEqual(AXRetryPolicy.budget(for: profile), AXRetryPolicy.blindBudget)
        XCTAssertEqual(AXRetryPolicy.budget(for: profile).worstCase, 0, "失明的 app 不该让用户等")
    }

    /// 判太早会误伤 Chrome 这类懒加载的 app——它们头一两次也可能失败。
    func testBlindVerdictNeedsSeveralFailures() {
        var profile = AXRetryPolicy.Profile()
        for _ in 0..<(AXRetryPolicy.blindAfterFailures - 1) {
            AXRetryPolicy.record(elementFound: false, text: nil, into: &profile)
        }
        XCTAssertEqual(AXRetryPolicy.budget(for: profile), AXRetryPolicy.probationBudget)
    }

    /// 一次成功就把失败计数清零——懒加载的 app 醒过来之后就该一直享受完整预算。
    func testSuccessResetsTheFailureStreak() {
        var profile = AXRetryPolicy.Profile()
        for _ in 0..<10 { AXRetryPolicy.record(elementFound: false, text: nil, into: &profile) }
        XCTAssertEqual(AXRetryPolicy.budget(for: profile), AXRetryPolicy.blindBudget)

        AXRetryPolicy.record(elementFound: true, text: nil, into: &profile)
        XCTAssertEqual(profile.consecutiveFailures, 0)
        XCTAssertEqual(AXRetryPolicy.budget(for: profile), AXRetryPolicy.lazyBudget)
    }

    /// 「拿到元素但没选中文字」必须算元素成功。否则一个正常 app 会被当成失明——
    /// 而这种情况在真实使用里**极常见**（点一下放光标就会走这条路）。
    func testElementFoundCountsAsSuccessEvenWithoutSelection() {
        var profile = AXRetryPolicy.Profile()
        for _ in 0..<20 { AXRetryPolicy.record(elementFound: true, text: nil, into: &profile) }
        XCTAssertEqual(AXRetryPolicy.budget(for: profile), AXRetryPolicy.lazyBudget)
    }

    // MARK: - 自动维护的白名单

    /// 没见过的 app 要兜底——这样新装的 AX 失明 app 第一次就能用，不需要谁去登记。
    func testUnknownAppGetsTheFallback() {
        XCTAssertTrue(AXRetryPolicy.allowsClipboardFallback(for: .init()))
    }

    /// AX 从它这里读出过文字 → 那条路是通的 → **不再动它的剪贴板**。
    /// 这是这份自动名单的全部价值：在正常 app 里空白处拖一下，不该白跑一遍 ⌘C。
    func testAppThatProducedTextNeverNeedsTheFallback() {
        var profile = AXRetryPolicy.Profile()
        AXRetryPolicy.record(elementFound: true, text: "读到的一段字", into: &profile)
        XCTAssertFalse(AXRetryPolicy.allowsClipboardFallback(for: profile))
        XCTAssertEqual(profile.textCaptures, 1)
    }

    /// **拿到元素不算数，真读出文字才算。** 一个 app 报告了可编辑控件、却从来不吐
    /// 选中文字，那它照样需要兜底；提前把它算成「可靠」会让它彻底读不到。
    func testElementWithoutTextStillNeedsTheFallback() {
        var profile = AXRetryPolicy.Profile()
        for _ in 0..<20 { AXRetryPolicy.record(elementFound: true, text: nil, into: &profile) }
        XCTAssertTrue(
            AXRetryPolicy.allowsClipboardFallback(for: profile),
            "只拿到元素、从没读到文字，不能算 AX 可靠"
        )
    }

    /// 空字符串不算「读到过」。
    func testEmptyTextDoesNotCountAsCaptured() {
        var profile = AXRetryPolicy.Profile()
        AXRetryPolicy.record(elementFound: true, text: "", into: &profile)
        XCTAssertEqual(profile.textCaptures, 0)
        XCTAssertTrue(AXRetryPolicy.allowsClipboardFallback(for: profile))
    }

    /// 失明的 app 永远要兜底——它读不到文字这件事不会变。
    func testBlindAppAlwaysGetsTheFallback() {
        var profile = AXRetryPolicy.Profile()
        for _ in 0..<20 { AXRetryPolicy.record(elementFound: false, text: nil, into: &profile) }
        XCTAssertTrue(AXRetryPolicy.allowsClipboardFallback(for: profile))
        XCTAssertEqual(profile.textCaptures, 0)
    }
}
