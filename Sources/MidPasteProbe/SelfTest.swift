import AppKit
import CoreGraphics
import Foundation
import MidPasteCore

/// 纯本地测量，**默认一个字符都不上屏**。
///
/// 要测真机上屏速度得显式 `--post-test --into <bundleID>`，而且中间有两道
/// 互锁（见 `measurePosting`）。
enum SelfTest {
    /// 终端类 app：即使 AX 说焦点可编辑也**绝不上屏**。
    /// 合成按键会被 shell 当成真实输入，甚至被当作命令执行。
    static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "io.alacritty",
        "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        "org.tabby", "com.termius.mac",
    ]

    static func run(into bundleID: String?, postTest: Bool) {
        print("MidPaste 探针 · 自测（纯本地，默认不上屏）")
        print(String(repeating: "─", count: 60))

        let limit = measureUnicodeCapacity()
        measureChunking(limit: limit)

        if postTest {
            guard let bundleID else {
                print("\n❌ `--post-test` 必须同时给 `--into <bundleID>`。")
                print("   这条测试会真的把字打进前台 app，所以要求你显式指定目标。")
                return
            }
            measurePosting(limit: limit, into: bundleID)
        } else {
            print("\n（未做上屏实测。测真机速度：selftest --post-test --into <bundleID>）")
        }
        print(String(repeating: "─", count: 60))
    }

    // MARK: - ① 单事件容量

    /// CoreGraphics 里承载 Unicode 的是**定长**字段，超出部分会被**静默丢弃**。
    /// 所以这个上限必须实测——假设错了，长文本会被悄悄截断，而且没有任何报错。
    ///
    /// 注意区分两件事：**存得下**（这个测量）和**送得到**（要 `--post-test` 才知道）。
    /// 事件里塞得下 128 个单元，不代表系统投递时不会把它拆开或丢掉。
    static func measureUnicodeCapacity() -> Int {
        print("\n① 单个键盘事件能带多少 UTF-16 单元（存得下 ≠ 送得到）")
        var measured = 0
        var ceiling: Int?
        let ladder = [1, 2, 4, 8, 16, 20, 21, 24, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192]

        for n in ladder {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { continue }
            var input = (0..<n).map { UInt16(0x41 + ($0 % 26)) }
            event.keyboardSetUnicodeString(stringLength: input.count, unicodeString: &input)

            var out = [UniChar](repeating: 0, count: n + 512)
            var actual = 0
            event.keyboardGetUnicodeString(
                maxStringLength: out.count,
                actualStringLength: &actual,
                unicodeString: &out
            )
            print("   请求 \(Format.padLeft("\(n)", 5)) → 实际存下 \(Format.padLeft("\(actual)", 5))")
            if actual >= n {
                measured = max(measured, n)
            } else if ceiling == nil {
                ceiling = actual
            }
        }

        let assumed = UnicodeChunker.assumedLimit
        print("   ── 实测容量: \(measured) 单元/事件"
            + (ceiling.map { "（截断点约 \($0)）" } ?? "（量程内未探到截断）"))
        print("      代码假定: \(assumed)")
        if measured < assumed {
            print("   ⚠️ 实测**小于**假定值 —— 必须把 UnicodeChunker.assumedLimit 调低到 \(measured)，")
            print("      否则超过部分会被静默丢掉（长文本粘贴不全，且无任何报错）。")
        } else if measured == 0 {
            print("   ⚠️ 一次都没成功，探测本身有问题。")
        } else {
            print("   ✅ 假定值安全（且偏保守 \(measured / max(assumed, 1))x）。")
        }
        print("   ⚠️ 但「存得下」不等于「送得到」：投递时系统是否拆包/丢弃只有真机")
        print("      上屏才验证得了，所以 M1 的分块上限仍应保守取值，并留可回退的间隔。")
        return measured > 0 ? measured : assumed
    }

    // MARK: - ② 分块基准

    static func measureChunking(limit: Int) {
        let text = String(repeating: "长文本粘贴测试abc，", count: 100)
        let chars = text.count
        let units = text.utf16.count
        let chunks = UnicodeChunker.chunks(text, limit: limit)
        let perScalar = text.unicodeScalars.count

        print("\n② 分块基准（\(chars) 字符 / \(units) UTF-16 单元，每块上限 \(limit)）")
        print("   分块后: \(chunks.count) 块 × 2 事件 = \(chunks.count * 2) 个事件")
        print("   textsync 逐 scalar 写法: \(perScalar) × 2 = \(perScalar * 2) 个事件")
        print("   事件数减少: \(String(format: "%.1f", Double(perScalar) / Double(max(chunks.count, 1))))x")
        print("   textsync 的 usleep(1000) 固定成本: ≥ \(perScalar) ms —— MidPaste 不需要它")

        let t0 = CFAbsoluteTimeGetCurrent()
        var built = 0
        for chunk in chunks {
            var units = chunk
            guard
                let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
            else { continue }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            built += 2
        }
        let dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        print("   仅**构造** \(built) 个事件: \(Format.ms(dt)) ms（未 post）")
        print("   → 上屏 \(chars) 字符的事件构造成本就在这个量级；")
        print("     剩余成本取决于目标 app 能多快吃下合成输入（要 --post-test 实测）")
        print("   → 对照 textsync: 同样文本 ≥ \(perScalar) ms，且是**塞在事件回调线程下次**的忙等")
    }

    // MARK: - ③ 上屏实测（两道互锁）

    static func measurePosting(limit: Int, into bundleID: String) {
        print("\n③ 上屏实测（会真的把字打进目标 app）")

        guard let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == bundleID else {
            let actual = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
            print("   ❌ 拒绝：当前前台是 `\(actual)`，不是 `\(bundleID)`。")
            print("      切到目标 app 的输入框里，再重跑同一条命令。")
            return
        }

        if terminalBundleIDs.contains(bundleID) {
            print("   ❌ 拒绝：`\(bundleID)` 是终端。合成按键会被 shell 当输入、甚至当命令执行。")
            return
        }

        guard let editable = AXProbe.focusedEditable(), editable else {
            let role = AXProbe.snapshot(trigger: "selftest", attemptWrite: false,
                                       startedAt: CFAbsoluteTimeGetCurrent()).role ?? "?"
            print("   ❌ 拒绝：当前焦点不是可编辑控件（role=\(role)）。")
            print("      把光标放进输入框里再跑。绝不盲打。")
            return
        }

        let body = String(repeating: "midpaste-selftest-", count: 30)   // 540 字符
        let chunks = UnicodeChunker.chunks(body, limit: limit)
        print("   目标: \(front.localizedName ?? "?") [\(bundleID)]")
        print("   内容: \(body.count) 字符，分 \(chunks.count) 块")

        let source = CGEventSource(stateID: .combinedSessionState)
        let t0 = CFAbsoluteTimeGetCurrent()
        for chunk in chunks {
            var units = chunk
            guard
                let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            else { continue }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        let dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        print("   上屏完成: \(Format.ms(dt)) ms（\(String(format: "%.2f", dt / Double(body.count))) ms/字符）")
        print("   → 请目视确认目标输入框里确实出现了这段文字。")
        print("   → 若出现残缺/乱序，说明分块边界或事件间隔需要收紧。")
    }
}
