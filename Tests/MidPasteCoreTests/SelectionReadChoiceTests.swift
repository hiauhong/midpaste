import XCTest

@testable import MidPasteCore

/// 这一组样本直接来自 2026-10-12 的实测（macOS 27.2 / 飞书）：
/// 同一段选区，`AXSelectedText` 给 211 单元 / 1 个换行，用户自己 ⌘C 出来的真值是
/// 220 / 10——非换行部分是同一个数，差的就是被拍平的那 9 个软换行。
final class SelectionReadChoiceTests: XCTestCase {
    /// 造一个**恰好** `units` 个 UTF-16 单元、其中 `newlines` 个是换行的字符串。
    /// 长度是这一层的唯一判据，所以样本长度必须精确。
    private func sample(units: Int, newlines: Int) -> String {
        String(repeating: "a", count: units - newlines)
            + String(repeating: "\n", count: newlines)
    }

    private func candidate(_ route: SelectionReadRoute, units: Int, newlines: Int = 0)
        -> SelectionReadCandidate {
        let text = sample(units: units, newlines: newlines)
        XCTAssertEqual(text.utf16.count, units, "样本自己得先准")
        return SelectionReadCandidate(route: route, text: text)
    }

    // MARK: - 主场景

    /// 飞书这一组：范围说 220，`selectedText` 只给 211 → 必须挑到对上的那条。
    func testFeishuCasePicksTheRouteThatMatchesTheRange() {
        let flat = candidate(.selectedText, units: 211, newlines: 1)
        let real = candidate(.stringForRange, units: 220, newlines: 10)
        let marker = candidate(.textMarker, units: 220, newlines: 10)

        let decision = SelectionReadChoice.decide(
            candidates: [flat, real, marker], selectedRangeLength: 220
        )

        XCTAssertEqual(decision?.chosen.route, .stringForRange, "两条都对上时按 routePriority 取靠前的")
        XCTAssertEqual(decision?.chosen.text, real.text)
        XCTAssertEqual(decision?.missingUnits, 0)
        XCTAssertEqual(decision?.expectedUnits, 220)
        XCTAssertEqual(decision?.matchedRange, true)
    }

    /// 控制组：长度本来就对得上（本机 Chrome 里那段 `<pre>` 文本）→ 不许再动它。
    func testWhenLengthAlreadyMatchesNothingChanges() {
        let text = candidate(.selectedText, units: 14, newlines: 2)
        let decision = SelectionReadChoice.decide(candidates: [text], selectedRangeLength: 14)

        XCTAssertEqual(decision?.chosen.route, .selectedText)
        XCTAssertEqual(decision?.chosen.text, text.text)
        XCTAssertEqual(decision?.matchedRange, true)
        XCTAssertEqual(decision?.missingUnits, 0)
    }

    /// 几条都不够长 → 取最长的那条止损，并且**如实报出少了多少**。
    /// 这个数字就是 Engine 决定「要不要走 ⌘C 兜底」的依据。
    func testWhenNothingMatchesItTakesTheLongestAndReportsTheShortfall() {
        let flat = candidate(.selectedText, units: 211, newlines: 1)
        let worse = candidate(.stringForRange, units: 200, newlines: 0)

        let decision = SelectionReadChoice.decide(
            candidates: [flat, worse], selectedRangeLength: 220
        )

        XCTAssertEqual(decision?.chosen.text, flat.text)
        XCTAssertEqual(decision?.missingUnits, 9)
        XCTAssertEqual(decision?.matchedRange, false)
    }

    // MARK: - 防「读多了」

    /// 比选区范围还长的读法必须扔掉。实测风险：text marker 那条在某些 app 上会
    /// 把整篇文档吐回来——真放过去就是把整篇文档贴进用户的光标处。
    func testCandidateLongerThanTheRangeIsRejected() {
        let flat = candidate(.selectedText, units: 211, newlines: 1)
        let wholeDocument = SelectionReadCandidate(
            route: .textMarker,
            text: String(repeating: "x", count: 5000)
        )

        let decision = SelectionReadChoice.decide(
            candidates: [wholeDocument, flat], selectedRangeLength: 220
        )

        XCTAssertEqual(decision?.chosen.text, flat.text, "绝不能挑那条比选区还长的")
        XCTAssertEqual(decision?.missingUnits, 9)
    }

    /// 一条都没落在范围里 → 这把尺子本身不可信（比如范围语义完全不是我猜的那样），
    /// 该拆掉它退回「没有范围」的规则，而不是照着它挑一条离谱的。
    func testWhenEveryCandidateExceedsTheRangeTheRulerIsDistrusted() {
        let big = SelectionReadCandidate(route: .textMarker, text: String(repeating: "x", count: 5000))
        let alsoBig = SelectionReadCandidate(
            route: .stringForRange, text: String(repeating: "y", count: 3000)
        )

        let decision = SelectionReadChoice.decide(
            candidates: [big, alsoBig], selectedRangeLength: 100
        )

        XCTAssertEqual(decision?.chosen.text, alsoBig.text, "没有尺子时退到最短的一条")
        XCTAssertEqual(decision?.expectedUnits, nil)
        XCTAssertEqual(decision?.missingUnits, 0)
        XCTAssertEqual(decision?.matchedRange, false)
    }

    /// 同上，但有 `selectedText` 时优先用它——它是最通用、代价最低的那条。
    func testDistrustedRulerFallsBackToSelectedTextWhenPresent() {
        let selected = candidate(.selectedText, units: 200, newlines: 3)
        let wholeDocument = SelectionReadCandidate(
            route: .textMarker, text: String(repeating: "x", count: 5000)
        )

        let decision = SelectionReadChoice.decide(
            candidates: [wholeDocument, selected], selectedRangeLength: 100
        )

        XCTAssertEqual(decision?.chosen.route, .selectedText)
        XCTAssertNil(decision?.expectedUnits)
    }

    // MARK: - 边界

    func testWithoutAnyRangeSelectedTextWins() {
        let marker = candidate(.textMarker, units: 30)
        let selected = candidate(.selectedText, units: 10)

        let decision = SelectionReadChoice.decide(candidates: [marker, selected], selectedRangeLength: nil)

        XCTAssertEqual(decision?.chosen.route, .selectedText)
        XCTAssertNil(decision?.expectedUnits)
        XCTAssertEqual(decision?.missingUnits, 0)
    }

    func testWithoutSelectedTextItTakesTheShortest() {
        let long = candidate(.textMarker, units: 30)
        let short = candidate(.stringForRange, units: 10)

        let decision = SelectionReadChoice.decide(candidates: [long, short], selectedRangeLength: nil)

        XCTAssertEqual(decision?.chosen.text, short.text)
    }

    /// 范围长度 0 不是一把能用的尺子（比如控件报了个空范围）。
    func testZeroLengthRangeIsTreatedAsNoRange() {
        let selected = candidate(.selectedText, units: 10)
        let decision = SelectionReadChoice.decide(candidates: [selected], selectedRangeLength: 0)

        XCTAssertNil(decision?.expectedUnits)
        XCTAssertEqual(decision?.chosen.route, .selectedText)
    }

    func testNoCandidatesIsNil() {
        XCTAssertNil(SelectionReadChoice.decide(candidates: [], selectedRangeLength: 220))
    }

    /// 日志摘要得把「凭什么」写全：几条读法各多长、范围多长、用了谁。
    func testSummaryCarriesEveryLength() {
        let flat = candidate(.selectedText, units: 211, newlines: 1)
        let real = candidate(.stringForRange, units: 220, newlines: 10)
        let candidates = [flat, real]
        let decision = SelectionReadChoice.decide(candidates: candidates, selectedRangeLength: 220)!

        let summary = decision.summary(candidates)
        XCTAssertTrue(summary.contains("selectedText=211"), summary)
        XCTAssertTrue(summary.contains("stringForRange=220"), summary)
        XCTAssertTrue(summary.contains("范围=220"), summary)
        XCTAssertTrue(summary.contains("采用=stringForRange"), summary)
    }
}
