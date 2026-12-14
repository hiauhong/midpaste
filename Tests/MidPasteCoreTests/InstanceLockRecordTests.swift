import XCTest
@testable import MidPasteCore

/// 单实例锁文件格式的测试。
///
/// 为什么值得测：这个文件是**跨进程**读的（一个实例写、另一个实例读），而且读的一侧
/// 永远不知道写的一侧是哪个版本、有没有写完整（可能正读到半截）。所以它必须
/// 「怎么读都不崩、读不出来就当不知道」。下面钉的就是这几条。
final class InstanceLockRecordTests: XCTestCase {
    /// 整秒的时间：ISO8601 用 `.withInternetDateTime` 不带小数秒，
    /// 所以只有整秒的 Date 才能原样往返。
    private let wholeSecondDate = Date(timeIntervalSince1970: 1_758_700_323)

    func testRoundTripKeepsEveryField() {
        let original = InstanceLockRecord(pid: 4242, mode: "run --menubar", started: wholeSecondDate)
        let parsed = InstanceLockRecord.parse(original.rendered())
        XCTAssertEqual(parsed, original)
    }

    func testMissingFieldsAreSimplyAbsentNotEmpty() {
        let original = InstanceLockRecord(pid: 7)
        let text = original.rendered()
        XCTAssertEqual(text, "pid=7\n")
        XCTAssertFalse(text.contains("mode="), "缺的字段不该写成空值——「不存在」和「空串」是两件事")
        XCTAssertEqual(InstanceLockRecord.parse(text), original)
    }

    func testEmptyRecordRendersToNothingButStillParses() {
        let text = InstanceLockRecord().rendered()
        XCTAssertEqual(InstanceLockRecord.parse(text), InstanceLockRecord())
    }

    /// 半截写入 / 乱码 / 空文件：一律「不知道」，不许崩。
    func testGarbageYieldsAnEmptyRecordInsteadOfThrowing() {
        for garbage in ["", "\n", "这不是锁文件", "pid=\n", "pid=abc\n", "=\n", "pid"] {
            let parsed = InstanceLockRecord.parse(garbage)
            XCTAssertNil(parsed.pid, "「\(garbage)」不该解析出 pid")
            XCTAssertNil(parsed.mode)
            XCTAssertNil(parsed.started)
        }
    }

    /// 认不出的键忽略（未来版本可能加字段），认得出的照收。
    func testUnknownKeysAreIgnoredAndKnownOnesSurvive() {
        let parsed = InstanceLockRecord.parse("""
        future_field=whatever
        pid=99
        another_one=1
        mode=verify
        """)
        XCTAssertEqual(parsed.pid, 99)
        XCTAssertEqual(parsed.mode, "verify")
        XCTAssertNil(parsed.started)
    }

    /// 承重的一条：**模式名里的换行不能凭空造出一行**。
    /// 否则一个被污染的 mode 能在锁文件里伪装成另一个 pid，把人指去杀错的进程。
    func testModeCannotForgeASecondLine() {
        let evil = InstanceLockRecord(pid: 5, mode: "run\npid=1\nmode=fake")
        let text = evil.rendered()
        XCTAssertEqual(
            text.split(whereSeparator: \.isNewline).count, 2,
            "只该有 pid 和 mode 两行，换行必须被压掉"
        )
        let parsed = InstanceLockRecord.parse(text)
        XCTAssertEqual(parsed.pid, 5, "pid 不能被 mode 里伪造出来的那行盖掉")
        XCTAssertEqual(parsed.mode, "run pid=1 mode=fake")
    }

    /// 值里自带 `=` 要保留（只按第一个 `=` 切分）。
    func testValueContainingEqualsSignIsPreserved() {
        let parsed = InstanceLockRecord.parse("mode=run --debounce=200\n")
        XCTAssertEqual(parsed.mode, "run --debounce=200")
    }

    /// 另一个进程可能写 CRLF 或带缩进；两侧空白剥掉即可，不该影响识别。
    func testWhitespaceAndCRLFTolerated() {
        let parsed = InstanceLockRecord.parse("  pid = 12 \r\n\tmode=  run \r\n")
        XCTAssertEqual(parsed.pid, 12)
        XCTAssertEqual(parsed.mode, "run")
    }
}
