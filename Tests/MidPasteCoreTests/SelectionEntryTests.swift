import XCTest
@testable import MidPasteCore

/// 「什么算内容」这条判据的测试。
///
/// 它的来历是一次真机 bug（2026-10-04）：Chromium 把「选中的是个对象」报成
/// U+FFFC，肉眼不可见却不是空白，旧规则（只挡空白）把它当内容收下，于是
/// 「双击网页视频进全屏」会在鼠标旁闪一个「已复制」，缓冲区也被一串不可见
/// 字符顶掉。所以这里逐类钉住「不可见」的定义。
final class SelectionEntryTests: XCTestCase {
    private func usable(_ s: String) -> Bool { SelectionEntry(text: s).isUsable }

    // MARK: - 可见 / 不可见

    func testOrdinaryTextIsContent() {
        XCTAssertTrue(usable("a"))
        XCTAssertTrue(usable("你好"))
        XCTAssertTrue(usable("hello world"))
        XCTAssertTrue(usable("123"))
    }

    func testWhitespaceOnlyIsNotContent() {
        XCTAssertFalse(usable(""))
        XCTAssertFalse(usable(" "))
        XCTAssertFalse(usable("   \n\t\r "))
        XCTAssertFalse(usable("\u{00A0}"))          // 不换行空格
        XCTAssertFalse(usable("\u{3000}"))          // 全角空格
        XCTAssertFalse(usable("\u{2028}\u{2029}"))  // 行/段分隔符
    }

    /// 核心回归：Chromium 的「对象选中」标记。
    func testObjectReplacementCharacterIsNotContent() {
        XCTAssertFalse(usable("\u{FFFC}"))
        XCTAssertFalse(usable("\u{FFFC}\u{FFFC}\u{FFFC}"))
        XCTAssertFalse(usable("\u{FFFC} \u{FFFC}"))
    }

    func testZeroWidthAndFormatCharactersAreNotContent() {
        XCTAssertFalse(usable("\u{200B}"))   // 零宽空格
        XCTAssertFalse(usable("\u{200D}"))   // 零宽连接符（单独的它什么也不显示）
        XCTAssertFalse(usable("\u{FEFF}"))   // BOM / 零宽不换行空格
        XCTAssertFalse(usable("\u{00AD}"))   // 软连字符
        XCTAssertFalse(usable("\u{2060}"))   // word joiner
        XCTAssertFalse(usable("\u{200E}\u{200F}"))  // LRM/RLM
        XCTAssertFalse(usable("\u{0007}"))   // 控制字符（响铃）
    }

    func testMixedContentIsKept() {
        // 只要有一个可见字符，整段就是内容——**不做「清掉不可见字符再存」**：
        // 缓冲里存的必须是原文，动了就不是用户选的那段了。
        XCTAssertTrue(usable("a\u{FFFC}"))
        XCTAssertTrue(usable("\u{FFFC}\u{FFFC}消息\u{FFFC}"))
        XCTAssertTrue(usable("😀"))
        XCTAssertTrue(usable("\u{200B}文字"))
    }

    /// 未分配码位**算可见**：Swift 的 Unicode 表可能比系统旧，
    /// 把刚加进 Unicode 的新 emoji 判成「不可见」会误杀一次真捕获。
    func testUnassignedCodePointCountsAsContent() {
        XCTAssertTrue(usable("\u{0378}"))
    }

    // MARK: - 与缓冲的联动

    func testInvisibleCaptureLeavesBufferUntouched() {
        var buffer = SelectionBuffer()
        XCTAssertEqual(buffer.offer(SelectionEntry(text: "我真正选的字")), .appended)
        // 双击视频进全屏 → Chromium 报回一串 U+FFFC：绝不能顶掉上面那段
        XCTAssertEqual(buffer.offer(SelectionEntry(text: "\u{FFFC}\u{FFFC}\u{FFFC}")), .ignoredEmpty)
        XCTAssertEqual(buffer.latest?.text, "我真正选的字")
        XCTAssertEqual(buffer.history.count, 1)
    }

    // MARK: - 菜单标题

    func testMenuTitleCollapsesWhitespace() {
        let entry = SelectionEntry(text: "第一行\n\n第二行\t第三行")
        XCTAssertEqual(entry.menuTitle(), "第一行 第二行 第三行")
    }

    func testMenuTitleDropsInvisibleCharacters() {
        let entry = SelectionEntry(text: "\u{FFFC}\u{FFFC}可见的文字\u{200B}\u{FFFC}")
        XCTAssertEqual(entry.menuTitle(), "可见的文字")
    }

    func testMenuTitleTruncatesWithEllipsis() {
        let entry = SelectionEntry(text: String(repeating: "字", count: 100))
        let title = entry.menuTitle(maxCharacters: 10)
        XCTAssertEqual(title.count, 10)
        XCTAssertTrue(title.hasSuffix("…"))
        XCTAssertEqual(title, String(repeating: "字", count: 9) + "…")
    }

    func testMenuTitleKeepsShortTextAsIs() {
        XCTAssertEqual(SelectionEntry(text: "短").menuTitle(maxCharacters: 10), "短")
    }

    /// 理论上进不来（`isUsable` 挡着），但菜单不该因此显示一个空气泡。
    func testMenuTitleForInvisibleTextSaysSo() {
        XCTAssertEqual(SelectionEntry(text: "\u{FFFC}\u{200B}").menuTitle(), "（无可见字符）")
        XCTAssertEqual(SelectionEntry(text: "   ").menuTitle(), "（无可见字符）")
    }
}
