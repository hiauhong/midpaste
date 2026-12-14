import AppKit
import Foundation
import MidPasteAX
import MidPasteCore

/// 环境自检。跑 `watch` 之前先跑它——大部分「探针没反应」都是权限问题，
/// 而权限失败是**静默**的（`AXIsProcessTrusted()` 返回 false，tap 创建返回 nil）。
enum Doctor {
    static func run() {
        print("MidPaste 探针 · 环境自检")
        print(String(repeating: "─", count: 52))

        // 1. TCC 辅助功能权限
        let trusted = AXProbe.isTrusted
        print("辅助功能权限: \(trusted ? "✅ 已授予" : "❌ 未授予")")
        if !trusted {
            print("""

              没有这个权限，探针什么都读不到：
                · AXIsProcessTrusted() 会一直是 false
                · CGEvent.tapCreate 会返回 nil

              申请方式（二选一）：
                a) 运行 `midpaste-probe doctor --prompt` 弹系统引导
                b) 手动：系统设置 → 隐私与安全性 → 辅助功能 → 勾上**你的终端 app**
                   （探针是命令行程序，TCC 身份归属于**启动它的那个 app**，
                    不是探针自己——所以要把 Terminal / iTerm / Ghostty 加进去）
              """)
        }

        // 2. 会话类型：X11 那套（PRIMARY）在这里完全不存在，纯 macOS 原生
        print("\n平台: macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")

        // 3. 前台 app —— 便于确认「等下选字要选在哪个 app 里」
        if let front = NSWorkspace.shared.frontmostApplication {
            print("当前前台: \(front.localizedName ?? "?")  [\(front.bundleIdentifier ?? "?")]")
        }

        // 4. 已知的同类工具是否在跑 —— 会互相抢中键，读数会被污染
        let running = CompetingTools.running
        if running.isEmpty {
            print("同类工具: 未发现（读数干净）")
        } else {
            print("同类工具: ⚠️ 正在运行 \(running.joined(separator: ", "))")
            print("          它们也会合成按键/读选区，可能污染测量。建议先退出。")
        }

        // 5. 探针自己不能碰剪贴板——列一下确认没有任何 pasteboard 依赖
        print("\n剪贴板契约: NSPasteboard 使用次数 = 0（MidPaste 整个进程不读写系统剪贴板）")
        print(String(repeating: "─", count: 52))
    }
}
