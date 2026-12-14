import XCTest
@testable import MidPasteCore

final class SelectionBufferTests: XCTestCase {
    private func entry(_ s: String) -> SelectionEntry {
        SelectionEntry(text: s, sourceBundleID: "com.example.app")
    }

    func testEmptyTextIsRejectedAndLeavesBufferUntouched() {
        var buf = SelectionBuffer()
        _ = buf.offer(entry("kept"))

        XCTAssertEqual(buf.offer(entry("")), .ignoredEmpty)
        XCTAssertEqual(buf.offer(entry("   \n\t ")), .ignoredEmpty)
        // 关键：点一下把光标放进输入框会报空选区，绝不能覆盖已有内容
        XCTAssertEqual(buf.latest?.text, "kept")
        XCTAssertEqual(buf.history.count, 1)
    }

    func testFirstUsableEntryBecomesLatest() {
        var buf = SelectionBuffer()
        XCTAssertTrue(buf.isEmpty)
        XCTAssertEqual(buf.offer(entry("hello")), .appended)
        XCTAssertEqual(buf.latest?.text, "hello")
        XCTAssertEqual(buf.history.map(\.text), ["hello"])
    }

    func testLastWinsWithoutAccumulating() {
        var buf = SelectionBuffer()
        _ = buf.offer(entry("one"))
        _ = buf.offer(entry("two"))
        _ = buf.offer(entry("three"))
        XCTAssertEqual(buf.latest?.text, "three")
        XCTAssertEqual(buf.history.map(\.text), ["three", "two", "one"])
    }

    func testSameContentOnlyRefreshes() {
        var buf = SelectionBuffer()
        _ = buf.offer(entry("same"))
        XCTAssertEqual(buf.offer(entry("same")), .refreshed)
        // 拖选/双击会反复报回同一段内容，历史不该刷屏
        XCTAssertEqual(buf.history.count, 1)
        XCTAssertEqual(buf.latest?.text, "same")
    }

    func testSameContentFromAnotherAppStillOnlyRefreshes() {
        var buf = SelectionBuffer()
        _ = buf.offer(SelectionEntry(text: "x", sourceBundleID: "com.a"))
        XCTAssertEqual(buf.offer(SelectionEntry(text: "x", sourceBundleID: "com.b")), .refreshed)
        XCTAssertEqual(buf.history.count, 1)
    }

    func testCapacityEvictsOldest() {
        var buf = SelectionBuffer(capacity: 3)
        for s in ["a", "b", "c", "d"] { _ = buf.offer(entry(s)) }
        XCTAssertEqual(buf.history.map(\.text), ["d", "c", "b"])
        XCTAssertEqual(buf.latest?.text, "d")
    }

    func testCapacityIsAtLeastOne() {
        var buf = SelectionBuffer(capacity: 0)
        _ = buf.offer(entry("a"))
        _ = buf.offer(entry("b"))
        XCTAssertEqual(buf.history.map(\.text), ["b"])
    }

    func testManualOfferIsTagged() {
        var buf = SelectionBuffer()
        XCTAssertEqual(buf.offerManual("piped in"), .appended)
        XCTAssertEqual(buf.latest?.kind, .manual)
    }

    func testClearWipesEverything() {
        var buf = SelectionBuffer()
        _ = buf.offer(entry("a"))
        buf.clear()
        XCTAssertTrue(buf.isEmpty)
        XCTAssertTrue(buf.history.isEmpty)
    }

    func testisUsableTrimsWhitespaceOnly() {
        XCTAssertFalse(SelectionEntry(text: "  \n ").isUsable)
        XCTAssertTrue(SelectionEntry(text: " a ").isUsable)
    }
}
