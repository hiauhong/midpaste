import XCTest
@testable import MidPasteCore

/// 把三条契约变成**可执行的检查**，而不是文档里的一句声称。
///
/// 为什么值得为它写测试：这三条都靠「没人会不小心写出来」维持，而它们恰好是
/// 最容易被顺手破坏的东西——想让某个 app 里的捕获好用一点，最省事的写法就是
/// 合成一次 ⌘C；想让上屏更兼容一点，最省事的写法就是按一下 ⌘V。两种都会
/// 一瞬间把整个产品的定位搞没。
///
/// 一个 `grep` 级别的检查就能挡住这类退化，成本近乎为零。
final class ContractTests: XCTestCase {
    /// `.../Tests/MidPasteCoreTests/ContractTests.swift` → 包根目录
    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // MidPasteCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 包根
    }

    private func swiftFiles(under relative: String) -> [(url: URL, text: String)] {
        let root = packageRoot.appendingPathComponent(relative)
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil
        ) else { return [] }

        var out: [(URL, String)] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            out.append((url, text))
        }
        return out
    }

    private func relativePath(_ url: URL) -> String {
        url.path.replacingOccurrences(of: packageRoot.path + "/", with: "")
    }

    /// 剥掉注释和字符串字面量，只留**真正会执行的代码**。
    ///
    /// 这一步不是可选的美化：契约本身就要被写在注释里（「本类型不 import AppKit」
    /// 「全仓不该出现 NSPasteboard」），不剥掉的话检查会在**记录契约的那句话**上
    /// 报错——一个只会产生假阳性的检查等于没有检查。
    private func code(only source: String) -> String {
        var out = ""
        let chars = Array(source)
        var i = 0
        var blockDepth = 0
        var inLineComment = false
        var inString = false
        var inMultiline = false

        func peek(_ offset: Int) -> Character? {
            let idx = i + offset
            return idx < chars.count ? chars[idx] : nil
        }

        while i < chars.count {
            let c = chars[i]

            if inLineComment {
                if c == "\n" { inLineComment = false; out.append(c) }
                i += 1
                continue
            }
            if blockDepth > 0 {
                if c == "/", peek(1) == "*" { blockDepth += 1; i += 2; continue }
                if c == "*", peek(1) == "/" { blockDepth -= 1; i += 2; continue }
                i += 1
                continue
            }
            if inMultiline {
                if c == "\"", peek(1) == "\"", peek(2) == "\"" { inMultiline = false; i += 3; continue }
                i += 1
                continue
            }
            if inString {
                if c == "\\" { i += 2; continue }      // 转义
                if c == "\"" { inString = false }
                i += 1
                continue
            }

            if c == "/", peek(1) == "/" { inLineComment = true; i += 2; continue }
            if c == "/", peek(1) == "*" { blockDepth = 1; i += 2; continue }
            if c == "\"", peek(1) == "\"", peek(2) == "\"" { inMultiline = true; i += 3; continue }
            if c == "\"" { inString = true; i += 1; continue }

            out.append(c)
            i += 1
        }
        return out
    }

    // MARK: - 守护这些检查本身，别让它们悄悄变成空转

    func testScannerActuallyFindsSources() {
        XCTAssertGreaterThanOrEqual(
            swiftFiles(under: "Sources").count, 15,
            "扫到的文件太少，说明路径算错了——下面的契约检查会变成空转"
        )
    }

    func testStripperRemovesCommentsAndStringsButKeepsCode() {
        let source = """
        import AppKit   // 注释里的 import ApplicationServices 不算
        /* 块注释里的 NSPasteboard 也不算 */
        let a = "字符串里的 pasteboard 不算"
        let b = kVK_ANSI_C
        """
        let stripped = code(only: source)
        XCTAssertTrue(stripped.contains("import AppKit"))
        XCTAssertTrue(stripped.contains("kVK_ANSI_C"))
        XCTAssertFalse(stripped.contains("ApplicationServices"))
        XCTAssertFalse(stripped.contains("NSPasteboard"))
        XCTAssertFalse(stripped.lowercased().contains("pasteboard"))
    }

    /// 唯一允许碰剪贴板的文件。
    ///
    /// 2026-09-22 加的例外：微信这类 app **根本没实现辅助功能接口**（实测它整棵树
    /// 217 个元素里 188 个是菜单项、没有任何元素支持 AXSelectedText），AX 永远读不到，
    /// 只能靠合成 ⌘C 兜底。用户明确要求这个兜底是**全局**的。
    ///
    /// 例外收敛到一个文件，而且下面还有一条测试**钉死这个数量**——加第二个例外
    /// 必须显式改那条测试，改的时候就会被问一句「为什么」。
    private let clipboardExempt: Set<String> = ["Sources/MidPaste/ClipboardFallback.swift"]

    /// 契约①：**默认永不读写系统剪贴板。** 除了那一个例外，全仓不许出现剪贴板 API。
    func testNoPasteboardAPIOutsideTheOneExemptFile() {
        var offenders: [String] = []
        var sawExemptFile = false
        for (url, raw) in swiftFiles(under: "Sources") {
            let path = relativePath(url)
            let text = code(only: raw)
            let hit = text.range(of: "pasteboard", options: .caseInsensitive) != nil
            if clipboardExempt.contains(path) {
                if hit { sawExemptFile = true }
                continue
            }
            if hit { offenders.append(path) }
        }
        XCTAssertTrue(
            offenders.isEmpty,
            "契约①被破坏——只有 \(clipboardExempt) 允许碰剪贴板，但这些文件也出现了：\(offenders.joined(separator: ", "))"
        )
        XCTAssertTrue(
            sawExemptFile,
            "例外文件里已经找不到剪贴板 API 了——这个例外过期了，应当删掉，别留着口子"
        )
    }

    /// 钉死例外的数量。这条测试的意义就是：**想加第二个碰剪贴板的文件，必须来改这一行。**
    func testThereIsExactlyOneClipboardException() {
        XCTAssertEqual(
            clipboardExempt.count, 1,
            "剪贴板例外只能有一个文件。要加新的，先想清楚「为什么不能在现有那个文件里做」"
        )
    }

    /// 契约①的另一面：不许合成 ⌘C（捕获兜底）或 ⌘V（上屏）。
    ///
    /// 硬编码 `kVK_ANSI_C/V` 正是「写死 QWERTY」那种写法的指纹——在非 QWERTY
    /// 布局下会坏。MidPaste 根本不该有这条路。
    func testNoSyntheticCommandCorCommandV() {
        var offenders: [String] = []
        for (url, raw) in swiftFiles(under: "Sources") {
            let text = code(only: raw)
            for needle in ["kVK_ANSI_C", "kVK_ANSI_V"] {
                if text.contains(needle) {
                    offenders.append("\(relativePath(url)) → \(needle)")
                }
            }
        }
        XCTAssertTrue(
            offenders.isEmpty,
            "禁止合成 ⌘C/⌘V：\(offenders.joined(separator: ", "))"
        )
    }

    /// 上屏路径**永远**不许碰剪贴板：任何地方都不许合成 ⌘V。
    ///
    /// ⌘C 兜底是允许的（且只在唯一那个例外文件里）；⌘V 不是——它会把
    /// 「临时占用→恢复」那套竞态重新引回主路径，而那条路是刻意砍掉的。
    func testPastePathNeverUsesTheClipboard() {
        var offenders: [String] = []
        for (url, raw) in swiftFiles(under: "Sources") {
            let text = code(only: raw)
            for needle in ["postPaste", "keyCode(for: \"v\")"] where text.contains(needle) {
                offenders.append("\(relativePath(url)) → \(needle)")
            }
        }
        XCTAssertTrue(offenders.isEmpty, "上屏不许依赖剪贴板：\(offenders.joined(separator: ", "))")
    }

    /// 契约③的支撑：Core 必须能脱离平台框架编译，否则「逻辑可脱离权限测试」
    /// 就不成立了，`SelectionBuffer` 也就不能再宣称「物理上做不到碰剪贴板」。
    func testCoreImportsNoPlatformFrameworks() {
        let forbidden = ["import AppKit", "import ApplicationServices",
                         "import CoreGraphics", "import Carbon"]
        var offenders: [String] = []
        for (url, raw) in swiftFiles(under: "Sources/MidPasteCore") {
            let text = code(only: raw)
            for needle in forbidden where text.contains(needle) {
                offenders.append("\(relativePath(url)) → \(needle)")
            }
        }
        XCTAssertTrue(
            offenders.isEmpty,
            "Contract①/③ 的支撑被破坏——Core 不许 import 平台框架：\(offenders.joined(separator: ", "))"
        )
    }

    /// 契约③：不落盘。Core 里不许出现文件写入。
    func testCoreHasNoPersistence() {
        let forbidden = ["FileManager", "FileHandle", "write(to:", "UserDefaults"]
        var offenders: [String] = []
        for (url, raw) in swiftFiles(under: "Sources/MidPasteCore") {
            let text = code(only: raw)
            for needle in forbidden where text.contains(needle) {
                offenders.append("\(relativePath(url)) → \(needle)")
            }
        }
        XCTAssertTrue(
            offenders.isEmpty,
            "契约③被破坏——Core 不许有任何持久化路径：\(offenders.joined(separator: ", "))"
        )
    }
}
