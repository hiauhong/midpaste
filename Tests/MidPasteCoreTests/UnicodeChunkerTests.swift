import XCTest
@testable import MidPasteCore

final class UnicodeChunkerTests: XCTestCase {
    private func units(_ s: String) -> [UInt16] { Array(s.utf16) }

    func testEmptyTextYieldsNoChunks() {
        XCTAssertTrue(UnicodeChunker.chunks("").isEmpty)
        XCTAssertEqual(UnicodeChunker.eventCount(for: ""), 0)
    }

    func testASCIISplitsOnTheLimit() {
        XCTAssertEqual(UnicodeChunker.chunks("hello", limit: 2), [units("he"), units("ll"), units("o")])
        XCTAssertEqual(UnicodeChunker.chunks("hello", limit: 20), [units("hello")])
    }

    func testCJKCountsPerUTF16Unit() {
        XCTAssertEqual(UnicodeChunker.chunks("中文", limit: 20), [units("中文")])
        XCTAssertEqual(UnicodeChunker.chunks("中文字", limit: 2), [units("中文"), units("字")])
    }

    /// 切在代理对中间会把 emoji 劈成两个非法单元，上屏变成乱码。
    func testSurrogatePairIsNeverSplit() {
        let text = "a😀b"   // UTF-16: 61 D83D DE00 62
        for limit in 2...6 {
            let joined = UnicodeChunker.chunks(text, limit: limit).flatMap { $0 }
            XCTAssertEqual(joined, units(text), "limit=\(limit) 把代理对切坏了")
            // 每个 emoji 必须完整落在同一块里
            for chunk in UnicodeChunker.chunks(text, limit: limit) {
                let high = chunk.filter(UnicodeChunker.isHighSurrogate).count
                let low = chunk.filter(UnicodeChunker.isLowSurrogate).count
                XCTAssertEqual(high, low, "limit=\(limit) 块内高低位代理不配对")
            }
        }
    }

    func testConsecutiveEmojiWithTinyLimit() {
        let text = "😀😀😀"
        let chunks = UnicodeChunker.chunks(text, limit: 2)
        XCTAssertEqual(chunks, [units("😀"), units("😀"), units("😀")])
    }

    /// 兜底：块首正好是孤立低位代理（病态输入）也不能切出空块而卡死。
    /// Swift `String` 装不下孤立代理，所以只能在 UTF-16 单元层构造。
    func testPathologicalLeadingLowSurrogateDoesNotLoop() {
        let raw: [UInt16] = [0xDE00, 0x61, 0x62]
        let chunks = UnicodeChunker.chunks(utf16: raw, limit: 2)
        XCTAssertEqual(chunks.flatMap { $0 }, raw)
        XCTAssertFalse(chunks.contains(where: \.isEmpty))
    }

    /// 往返不变式：切块绝不能丢字符或改顺序。
    func testChunksRoundTripForEveryLimit() {
        let samples = [
            "hello world",
            "中文标点，测试。",
            "mix 混排 😀🎉 and \u{1F1E8}\u{1F1F3} flags",
            "line1\nline2\ttab",
            String(repeating: "长", count: 137),
            String(repeating: "😀", count: 41),
        ]
        for s in samples {
            for limit in [2, 3, 7, 20, 21, 64] {
                let joined = UnicodeChunker.chunks(s, limit: limit).flatMap { $0 }
                XCTAssertEqual(joined, units(s), "\(s.prefix(12))… limit=\(limit)")
            }
        }
    }

    func testEventCountEstimates() {
        // 1000 字符：逐 scalar 要 1000 个事件；按 M0 实测的保守上限只要 4 个
        let text = String(repeating: "x", count: 1000)
        XCTAssertEqual(UnicodeChunker.eventCount(for: text, limit: 20), 50)
        XCTAssertEqual(UnicodeChunker.eventCount(for: text, limit: 256), 4)
    }

    /// 默认上限是 M0 实测之后定的保守值，别悄悄改小。
    func testDefaultLimitIsTheMeasuredConservativeValue() {
        XCTAssertEqual(UnicodeChunker.assumedLimit, 256)
    }

    func testEstimatedSecondsUsesPerEventDelay() {
        let text = String(repeating: "x", count: 1000)   // limit 20 → 50 事件
        XCTAssertEqual(
            UnicodeChunker.estimatedSeconds(for: text, limit: 20, delayPerEvent: 0.001),
            0.05,
            accuracy: 1e-9
        )
    }

    /// limit < 2 会撞 precondition（放不下一个代理对），所以下界就是 2。
    /// 这里只钉住「下界可用」，崩溃语义交给 precondition 本身。
    func testLimitTwoIsTheUsableMinimum() {
        XCTAssertEqual(UnicodeChunker.chunks("ab", limit: 2), [units("ab")])
        XCTAssertEqual(UnicodeChunker.chunks("abc", limit: 2), [units("ab"), units("c")])
    }
}
