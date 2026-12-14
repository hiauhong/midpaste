import AppKit
import CoreGraphics
import Foundation
import MidPasteCore

/// M1 的自检：验证**真实的分块上屏路径**（`KeySynthesizer`）能不能把内容
/// 逐字送进一个真实文本控件。
///
/// 为什么要在自己进程里做：这样**锁屏 / 没有前台焦点时也能跑**，而且不碰用户
/// 任何 app、不需要用户配合。生产路径（发到窗口系统）需要前台焦点，没法自动化
/// 验证，但「切块 + Unicode 编码 + 内容保真」这一段是共用代码，这里验到了它，
/// 剩下的就只是投递层。
///
/// 用的是注入 `Poster` 的办法（见 `KeySynthesizer.Poster`），所以**跑的是同一份
/// 分块与编码逻辑**，不是另写一条捷径。
enum SelfCheck {
    static func run() -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 220))
        textView.isEditable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)

        print("MidPaste · M1 自检（进程内，不碰任何用户 app）")
        print(String(repeating: "─", count: 84))

        let cases: [(String, [Int])] = [
            ("ASCII 变化字符（能验出乱序/丢段）", [8, 64, 256, 1024]),
            ("CJK 混排", [7, 256]),
            ("代理对（emoji / 旗帜）", [2, 3, 256]),
            ("含换行与制表", [16]),
        ]

        var allOK = true

        print(Format.row(["每块上限", "字符数", "事件数", "结果"], widths: [10, 8, 8, 40]))
        print(String(repeating: "─", count: 84))

        for (label, limits) in cases {
            for limit in limits {
                let expected = sample(for: label, limit: limit)
                textView.string = ""

                let ok = KeySynthesizer.type(expected, limit: limit, interChunkDelay: 0) { cgEvent, isKeyDown in
                    // 只喂 keyDown：keyUp 也喂进去会插入两遍
                    guard isKeyDown, let ns = NSEvent(cgEvent: cgEvent) else { return }
                    textView.keyDown(with: ns)
                }

                let got = textView.string
                let passed = ok && got == expected
                if !passed { allOK = false }

                let note: String
                if !ok {
                    note = "❌ 事件构造失败"
                } else if got == expected {
                    note = "✅ 逐字一致  「\(label)」"
                } else if got.isEmpty {
                    note = "❌ 一个字符都没到  「\(label)」"
                } else if got.count == expected.count {
                    note = "⚠️ 长度对但内容不符（乱序/串位）  「\(label)」"
                } else {
                    note = "⚠️ 残缺 \(got.count)/\(expected.count)  「\(label)」"
                }

                print(Format.row(
                    ["\(limit)", "\(expected.count)", "\(KeySynthesizer.eventCount(for: expected, limit: limit))", note],
                    widths: [10, 8, 8, 40]
                ))
            }
        }

        print(String(repeating: "─", count: 84))
        if allOK {
            print("✅ 分块与编码逐字保真。")
            print("   这一段用的是**注入的投放点**（直派），所以它没验 post 到窗口系统那一层。")
            print("   要验那一层和解锁桌面的全链路：`midpaste verify`（需要解锁的桌面）。")
        } else {
            print("❌ 有失败项，分块或编码有问题，先修这个再谈实测。")
        }
        return allOK
    }

    /// 每个用例给一段**有区分度**的样本：全同字符时「长度对」和「内容对」
    /// 是同一个信号，验不出乱序和丢中段。
    private static func sample(for label: String, limit: Int) -> String {
        let count = max(4, limit)
        if label.hasPrefix("CJK") {
            let pool = Array("中文标点，测试用例混排。")
            return String((0..<count).map { pool[$0 % pool.count] })
        }
        if label.hasPrefix("代理对") {
            let pool = ["😀", "🎉", "🇨🇳", "𠀋", "a", "中"]
            return (0..<max(2, count / 2)).map { pool[$0 % pool.count] }.joined()
        }
        if label.hasPrefix("含换行") {
            let pool = Array("ab\ncd\tef")
            return String((0..<count).map { pool[$0 % pool.count] })
        }
        let scalars = (0..<count).compactMap { UnicodeScalar(0x61 + ($0 % 26)) }
        return String(String.UnicodeScalarView(scalars))
    }
}

/// 自检用的极简列对齐（不依赖探针里的 `Format`，那一层属于 M0 工具）。
enum Format {
    static func row(_ cells: [String], widths: [Int]) -> String {
        zip(cells, widths)
            .map { cell, width in
                let pad = max(0, width - displayWidth(cell))
                return cell + String(repeating: " ", count: pad)
            }
            .joined(separator: "  ")
    }

    static func displayWidth(_ s: String) -> Int {
        s.unicodeScalars.reduce(0) { $0 + (isWide($1) ? 2 : 1) }
    }

    private static func isWide(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3,
             0xF900...0xFAFF, 0xFE30...0xFE6F, 0xFF00...0xFF60,
             0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }
}
