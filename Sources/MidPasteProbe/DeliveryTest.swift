import AppKit
import CoreGraphics
import Foundation
import MidPasteCore

/// 投递实测：**在探针自己进程里**建一个真实 `NSTextView`，把合成事件喂进去读回来。
///
/// 为什么要有它：`measureUnicodeCapacity` 只证明了事件**存得下** 8192 个单元，
/// 但「上屏」的成败取决于**投递**环节——系统可能拆包、可能丢尾、目标 app 可能
/// 只吃第一段。这一半只有真上屏才知道。
///
/// 为什么敢做：目标是**我们自己**的 NSTextView，不是用户的 app。不碰用户文档、
/// 不需要用户配合、失败也不留痕。（`selftest --post-test` 那条路是往别人的 app
/// 里打字，所以它有两道互锁、默认关闭。）
///
/// 两种派发方式：
/// - `直派`（默认）：CGEvent → NSEvent → `textView.keyDown(with:)`。
///   不需要前台焦点，锁屏也能跑。量的是 **app 侧输入路径**接不接受长事件。
/// - `--focused`：真往窗口系统 post，需要窗口拿到键盘焦点。
///   多量一层窗口投递，但锁屏时跑不了。
enum DeliveryTest {
    static func run(limits: [Int]?, focused: Bool) -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(focused ? .regular : .accessory)
        if focused { app.finishLaunching() }

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 220))
        textView.isEditable = true
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)

        var window: NSWindow?
        if focused {
            let w = NSWindow(
                contentRect: NSRect(x: 200, y: 200, width: 540, height: 260),
                styleMask: [.titled, .closable], backing: .buffered, defer: false
            )
            w.title = "MidPaste 投递实测（本窗口是探针自己的）"
            w.level = .floating
            w.contentView?.addSubview(textView)
            w.makeKeyAndOrderFront(nil)
            w.makeFirstResponder(textView)
            app.activate(ignoringOtherApps: true)
            pump(0.6)
            window = w

            guard w.isKeyWindow else {
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
                print("❌ `--focused` 模式下窗口拿不到键盘焦点（当前前台是 \(front)）。")
                print("   锁屏 / 无 GUI 会话时必然如此。去掉 `--focused` 可走直派路径。")
                w.orderOut(nil)
                return false
            }
        }

        let ladder = limits ?? [8, 20, 64, 128, 512, 2048, 8192, 16384]
        print("\n③ 投递实测（\(focused ? "窗口 post" : "直派")，自建 NSTextView，不碰任何用户 app）")
        print("   " + Format.pad("每块单元", 10) + Format.pad("块数", 6) + Format.pad("事件数", 8)
            + Format.pad("期望字符", 10) + Format.pad("实到", 8) + Format.pad("耗时", 10) + "结果")
        print("   " + String(repeating: "─", count: 78))

        var best: Int?
        for limit in ladder {
            // 用**变化**的字符，不用一长串 'a'：全同字符时「长度对」和「内容对」
            // 是同一个信号，看不出乱序/重复/丢中段。ASCII 也把「代理对边界」
            // 和「投递上限」两件事分开，一次只量一个变量。
            let expected = variedASCII(count: max(4, limit))
            let chunks = UnicodeChunker.chunks(expected, limit: limit)

            textView.string = ""
            pump(0.05)

            let t0 = CFAbsoluteTimeGetCurrent()
            if focused {
                postThroughWindowServer(chunks)
            } else {
                dispatchDirectly(chunks, to: textView)
            }
            // 只计派发本身；后面的等待是让 AppKit 处理完，不算进耗时
            let dispatchMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            pump(0.2)

            let got = textView.string
            let note: String
            if got == expected {
                note = "✅ 完整且内容一致"
                best = max(best ?? 0, limit)
            } else if got.isEmpty {
                note = "❌ 一个字符都没到"
            } else if got.count == expected.count {
                note = "⚠️ 长度对但内容不符（乱序/串位）"
            } else {
                note = "⚠️ 残缺 \(got.count)/\(expected.count)"
            }

            print("   " + Format.pad("\(limit)", 10) + Format.pad("\(chunks.count)", 6)
                + Format.pad("\(chunks.count * 2)", 8) + Format.pad("\(expected.count)", 10)
                + Format.pad("\(got.count)", 8) + Format.pad(Format.ms(dispatchMS) + "ms", 10) + note)
        }

        window?.orderOut(nil)
        pump(0.1)

        print("   " + String(repeating: "─", count: 78))
        if let best {
            print("   ✅ 实测**可投递**上限: \(best) 字符/事件")
            print("      M1 的分块上限可以按这个数量级取，仍建议留一档余量。")
        } else {
            print("   ❌ 全部失败——这条投递路径在这个环境下不工作，需要人工排查。")
        }
        return best != nil
    }

    /// 直派：不进窗口系统，直接喂给文本控件的输入路径。
    private static func dispatchDirectly(_ chunks: [[UInt16]], to textView: NSTextView) {
        let source = CGEventSource(stateID: .combinedSessionState)
        for chunk in chunks {
            var units = chunk
            guard let cg = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) else { continue }
            cg.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            guard let ns = NSEvent(cgEvent: cg) else { continue }
            textView.keyDown(with: ns)
        }
    }

    /// 真投递：走 window server（需要前台焦点）。
    private static func postThroughWindowServer(_ chunks: [[UInt16]]) {
        let source = CGEventSource(stateID: .combinedSessionState)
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
    }

    private static func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    /// "abcdefg…xyzabcdefg…" —— 内容有区分度，能验出乱序和丢段。
    private static func variedASCII(count: Int) -> String {
        let scalars = (0..<count).compactMap { UnicodeScalar(0x61 + ($0 % 26)) }
        return String(String.UnicodeScalarView(scalars))
    }
}
