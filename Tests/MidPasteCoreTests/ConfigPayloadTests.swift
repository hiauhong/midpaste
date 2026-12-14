import XCTest

@testable import MidPasteCore

/// 这一组守的是一个**已经踩过的静默失效**（2026-10-12）：
/// 往配置结构里加字段之后，老配置文件解码抛 `keyNotFound`，而产品那边的策略是
/// 「读不出来就当作空配置」——于是用户已经写好的配置被**悄悄丢掉**，
/// 表现是「菜单栏图标怎么变回老版本那个字母 M 了」，界面上没有任何提示。
final class ConfigPayloadTests: XCTestCase {
    private func decode(_ json: String) throws -> ConfigPayload {
        try JSONDecoder().decode(ConfigPayload.self, from: Data(json.utf8))
    }

    /// 磁盘上那份真实的老文件（9 月 24 日由**没有** `preferClipboardFor` 的版本写出）。
    /// 这条就是那次事故的回归测试：老文件必须照旧读得出图标。
    func testOldFileWithoutNewKeyStillKeepsItsValues() throws {
        let old = #"{"menuBarIcon":"pages-big","noClipboardFallbackFor":["com.tencent.xinWeChat"]}"#
        let payload = try decode(old)

        XCTAssertEqual(payload.menuBarIcon, "pages-big", "图标不能被静默丢掉")
        XCTAssertEqual(payload.noClipboardFallbackFor, ["com.tencent.xinWeChat"])
        XCTAssertEqual(payload.preferClipboardFor, [], "缺的新键就拿默认值")
    }

    /// 加字段以外的另一种老文件：什么都没有。
    func testEmptyObjectDecodesToDefaults() throws {
        let payload = try decode("{}")

        XCTAssertNil(payload.menuBarIcon)
        XCTAssertEqual(payload.noClipboardFallbackFor, [])
        XCTAssertEqual(payload.preferClipboardFor, [])
    }

    /// 未来版本多写的键，老版本读的时候不该炸（同一个容错方向）。
    func testUnknownKeysAreIgnored() throws {
        let future = #"{"menuBarIcon":"m-wide","somethingFromTheFuture":{"nested":1}}"#
        let payload = try decode(future)

        XCTAssertEqual(payload.menuBarIcon, "m-wide")
    }

    /// 坏文件仍然要抛——调用方（`Config.load`）靠这个决定「当作空配置」，
    /// 而不是把半截数据当真。
    func testMalformedJSONStillThrows() {
        XCTAssertThrowsError(try decode("{ not json"))
    }

    func testRoundTripKeepsEverything() throws {
        let original = ConfigPayload(
            noClipboardFallbackFor: ["com.tencent.xinWeChat"],
            preferClipboardFor: ["com.electron.lark"],
            menuBarIcon: "pages-big"
        )
        let data = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(ConfigPayload.self, from: data), original)
    }

    // MARK: - 两个开关的语义

    /// 兜底默认允许；进了 `noClipboardFallbackFor` 才拒绝（微信那种）。
    func testAllowsClipboardFallbackSemantics() {
        let payload = ConfigPayload(noClipboardFallbackFor: ["com.tencent.xinWeChat"])

        XCTAssertTrue(payload.allowsClipboardFallback(for: "com.electron.lark"))
        XCTAssertTrue(payload.allowsClipboardFallback(for: nil), "拿不到 bundle id 时按允许处理")
        XCTAssertFalse(payload.allowsClipboardFallback(for: "com.tencent.xinWeChat"))
    }

    /// 逃生口默认关着，只有明确列出来的 app 才「宁可动剪贴板」。
    func testPrefersClipboardFallbackSemantics() {
        let payload = ConfigPayload(preferClipboardFor: ["com.electron.lark"])

        XCTAssertTrue(payload.prefersClipboardFallback(for: "com.electron.lark"))
        XCTAssertFalse(payload.prefersClipboardFallback(for: "com.google.Chrome"))
        XCTAssertFalse(payload.prefersClipboardFallback(for: nil))
    }
}
