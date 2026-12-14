import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MidPasteAX
import MidPasteCore

/// M1 的**端到端验证**：在探针自己进程里建一个真实窗口 + `NSTextView`，然后
/// 把三层链路逐段跑一遍，每段单独报结果。
///
/// 为什么不是在 Safari 里手点一下「看看行不行」：那样失败了只知道「没反应」，
/// 分不清是**捕获没读到**、**门禁放行了**、还是**上屏没送到**。而这三层的失败
/// 原因和修法完全不同。这里每段都独立断言，失败直接指到具体那一层。
///
/// 为什么安全：
/// - 目标是**自己的**窗口和**自己的**文本控件，不碰用户任何 app、不改任何文档。
/// - 合成事件前**必须**确认窗口拿到了键盘焦点——拿不到就整段跳过。否则合成的
///   中键会落到当时前台的那个 app 上（那才是真的危险）。
///
/// 退出码把「没验成」和「验失败」分开，因为这两件事的下一步动作完全不同：
///   0 = 全部通过
///   1 = 有检查项**失败**（真 bug，去看上面哪一层）
///   2 = **前置条件不满足**（没权限 / 有密码框持焦点 / 已有别的实例在跑）——可以修
///   3 = **环境不具备**（锁屏）——不是失败，解锁后重跑同一条命令
enum Verify {
    private static var failures = 0

    /// 入口。
    ///
    /// 关键约束（本机实测）：**只有 active app 的窗口能成为 key window**，而裸
    /// 可执行文件永远激活不了自己（`isActive` 恒为 false）。所以要做需要焦点的
    /// 那几层，必须经由 `.app` bundle + LaunchServices 启动。
    ///
    /// 但 `open` 会吞掉 stdout、也不回传退出码，所以 bundle 里的实例把报告写文件，
    /// 由外面的实例读回来再打印。这样对用户仍然是**一条命令**。
    static func run(reportPath: String? = nil, lockHeldByParent: Bool = false) -> Int32 {
        // 不在 bundle 里、也没被要求写报告 → 经 bundle 重跑自己。
        //
        // 单实例锁在**这里**取：它覆盖「外层 + 内层」整段（外层会 waitUntilExit 等内层），
        // 所以内层不带自己的那一次取锁。不这么分的话，外层正拿着锁等内层、内层又想取同一把
        // ——verify 会把自己挡在门外，而且是永久等待。
        if reportPath == nil, Bundle.main.bundleIdentifier == nil {
            guard SingleInstance.acquireOrRefuse(mode: "verify") else { return 2 }
            return runInsideBundle()
        }

        var redirected = false
        if let reportPath {
            // 用 freopen 把 stdout 直接接到文件：这样下面所有 print 原样进报告，
            // 不用为了「顺便写文件」把每处 print 都改成收集器。
            redirected = freopen(reportPath, "w", stdout) != nil
        }

        // 取锁放在 freopen **之后**：万一被拒绝（例如有人照 build-app.sh 打印的用法
        // 直接 `open … --args verify`），拒绝说明也会落进报告文件，
        // 而不是丢在被 `open` 吞掉的 stdout 里。
        //
        // 被拒绝时**也必须写 .exit**（实测踩过：早期版本直接 return 2，`.exit` 就没落盘，
        // 读报告的一侧只看到一份没有退出码的报告，还得靠猜）。所以这里不提前 return，
        // 统一走下面的收尾。
        let refusedByLock = !lockHeldByParent && !SingleInstance.acquireOrRefuse(mode: "verify")
        let code = refusedByLock ? 2 : performChecks()

        if redirected { fflush(stdout) }
        if let reportPath {
            try? "\(code)".write(toFile: reportPath + ".exit", atomically: true, encoding: .utf8)
        }
        return code
    }

    private static func performChecks() -> Int32 {
        print("MidPaste · M1 端到端验证")
        print(String(repeating: "─", count: 78))

        // 用 if 而不是 guard：guard 的 else 体必须以 return/throw 结束，
        // 而这里授权成功之后要**继续往下跑**（踩过：写成 guard 直接编译不过）。
        if !AXAccess.isTrusted {
            // 主动弹系统引导：经 bundle 运行时 TCC 算在这个 app 头上，
            // 首次必然要用户自己去勾一次。
            _ = AXAccess.promptForTrust()
            let identity = Bundle.main.bundleIdentifier ?? "裸可执行文件"
            print("""
            ⏳ 需要辅助功能权限（当前身份：\(identity)）
               路径：\(Bundle.main.bundlePath)

               刚弹过系统引导。若没看到，手动去
               系统设置 → 隐私与安全性 → 辅助功能 → 把 MidPaste 打开。

               注意授权对象是 **app bundle**，不是你的终端 —— 这是 TCC 的规则：
               权限算在 bundle 身份上，而 bundle 里的进程才能拿到 key window。

               正在**等待授权**（最多 60 秒），你勾上之后本次运行会自动继续 ——
               这样能避免「调用完引导就退出、系统来不及落实授权」那种情况。
            """)
            if !waitForTrust(timeout: 60) {
                print("""
                ❌ 等待超时，仍未授权。

                   如果系统设置里**已经有** MidPaste 且是打开的，那多半是它的
                   cdhash 变了（ad-hoc 签名下每次重新打包都会变），旧授权对不上。
                   办法：在列表里选中它按 `-` 删掉，再跑一次本命令重新授权，
                   然后**不要再重新打包**。
                """)
                return 2
            }
            print("✅ 已授权，继续往下跑。\n")
        }

        // ⓪ 层既不需要前台焦点，**也不受 Secure Input 影响**（它只看事件流），
        // 所以放在所有门禁之前——锁屏时也能跑，能多验一层是一层。
        checkInjectionLink()

        // 同类工具会抢中键：轻则 MidPaste 收不到，重则两边各贴一次得到双份。
        // 两种都长得像「MidPaste 有 bug」，所以在这里就挡住，别让它变成假失败。
        let rivals = CompetingTools.running
        if !rivals.isEmpty {
            failures += 1
            print("\n❌ 有同类工具正在运行：\(rivals.joined(separator: ", "))")
            print("   它们也装事件 tap、也吞中键，会让中键全链路的结论不可信")
            print("   （最典型的表现是内容贴了两份）。先退出它们再跑。")
            return 2
        }

        if SecureInput.isEnabled {
            if SessionInfo.isScreenLocked {
                // 锁屏时登录窗口自己持有密码框 —— 说清楚，别让人去找不存在的窗口
                print("""

                ⏭️  以下检查需要前台焦点，本轮跳过。
                    屏幕锁着，登录窗口持有密码框，所以 Secure Input 是开着的。
                    解锁桌面后重跑这一条即可（⓪ 层已经验过了）。
                """)
                return 3
            }
            print("\n❌ 当前有密码框持焦点，Secure Input 开着——合成按键会被系统抑制。")
            print("   让那个窗口失焦后重跑（这不是失败，是环境）。")
            return 2
        }
        print("前置  ✅ 辅助功能权限已授予；Secure Input 未开启")

        // ── 自建窗口 ──────────────────────────────────────────────
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)   // 要真的能成为前台 app 才拿得到焦点
        app.finishLaunching()

        let textView = NSTextView(frame: NSRect(x: 12, y: 12, width: 560, height: 240))
        textView.isEditable = true
        textView.isRichText = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)

        let window = NSWindow(
            contentRect: NSRect(x: 240, y: 240, width: 584, height: 264),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "MidPaste 验证窗口（这个窗口是 MidPaste 自己的）"
        window.level = .floating
        window.contentView?.addSubview(textView)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        app.activate(ignoringOtherApps: true)
        pump(0.9)

        guard window.isKeyWindow else {
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
            print("""

            ⏭️  跳过其余检查（需要前台焦点）。
                窗口拿不到键盘焦点（当前前台是 \(front)）。
                锁屏 / 无 GUI 会话时必然如此——解锁桌面后再跑这一条。
            """)
            window.orderOut(nil)
            print(String(repeating: "─", count: 78))
            print("结果：环境不具备，未验证（不是失败）。")
            return 3
        }
        print("窗口  ✅ 已拿到键盘焦点，可以做需要前台焦点的检查")

        // ── 第一层：捕获（真的走 AXCapture.read） ──────────────────
        checkCapture(textView: textView)

        // ── 第二层：上屏（真的走生产 Paster.inject） ───────────────
        checkInjection(textView: textView)

        // ── 第三层：中键全链路（合成鼠标事件） ─────────────────────
        checkMiddleClickLoop(textView: textView, window: window)

        window.orderOut(nil)
        pump(0.1)

        print(String(repeating: "─", count: 78))
        if failures == 0 {
            print("✅ 三层全部通过。M1 的链路（捕获 → 缓存 → 中键 → 上屏）在本机成立。")
            print("   剩下唯一没被覆盖的是「真实硬件中键」，而它走的是同一段代码路径。")
            return 0
        }
        print("❌ \(failures) 项失败——上面每条都标了是哪一层。")
        return 1
    }

    // MARK: - 第零层：注入链路（不需要前台焦点）

    /// 回调是 C 函数指针，**不能捕获上下文**，所以标记和结果都得从 refcon 传。
    private final class LoopbackProbe {
        let marker: Int64
        var seen = false

        init(marker: Int64) { self.marker = marker }
    }

    /// 验证 `KeySynthesizer` 用的那条 post 路径在这台机器上真的通。
    ///
    /// 为什么需要它：`selfcheck` 为了在无焦点环境下可测，给 `KeySynthesizer`
    /// 注入了一个直派投放点——所以它验的是**分块与编码**，从来没验过
    /// `event.post(tap: .cghidEventTap)` 本身。而那条路是完全可能**静默不通**的。
    ///
    /// 办法：给合成事件打一个 `eventSourceUserData` 标记，然后用自己的
    /// `.listenOnly` session tap 去找它。找到了就说明事件真的进了系统事件流。
    ///
    /// **实测发现（2026-09-21，macOS 27.0）**：Secure Input 开着时事件**进不了
    /// 事件流**——连自己的 session tap 都收不到；关着时能收到。所以 Secure Input
    /// 不只是「抑制投递」，它是在**注入点**就把键盘事件拦掉了。MidPaste 在
    /// `Paster` 里对着 Secure Input 直接拒绝，因此不是保守，是唯一有意义的选择。
    private static func checkInjectionLink() {
        print("\n⓪ 注入链路：合成的事件真的进入系统事件流了吗（不需要前台焦点）")

        let probe = LoopbackProbe(marker: 0x4D50_0001)   // "MP"
        var tap: CFMachPort?
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(1) << CGEventType.keyDown.rawValue,
            callback: { _, _, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let probe = Unmanaged<LoopbackProbe>.fromOpaque(refcon).takeUnretainedValue()
                if event.getIntegerValueField(.eventSourceUserData) == probe.marker {
                    probe.seen = true
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(probe).toOpaque()
        )

        guard let tap else {
            failures += 1
            print("   ❌ 回环 tap 创建失败（权限或环境问题）")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        pump(0.2)

        var units = Array("L".utf16)
        if let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            event.setIntegerValueField(.eventSourceUserData, value: probe.marker)
            event.post(tap: .cghidEventTap)          // ← 和产品用的是同一个投放点
        }
        pump(0.6)

        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)

        if probe.seen {
            print("   ✅ 带标记的事件被自己的 session tap 收到了 —— post 路径通畅")
            return
        }

        // 收不到的时候要分清「环境如此」和「代码坏了」——把它们都报成 ❌
        // 会让这条检查在最需要它说话的时候（锁屏）变成噪音。
        if SecureInput.isEnabled {
            print("   ⏭️  预期内地收不到：Secure Input 开着。")
            print("      实测：Secure Input 会在**注入点**就把键盘事件拦掉，")
            print("      连自己的 session tap 都看不到——不只是「投递被抑制」。")
            print("      这正是 Paster 对着 Secure Input 直接拒绝的依据。")
        } else {
            failures += 1
            print("   ❌ 没收到自己 post 的事件 —— 注入路径在本环境不通")
            print("      （这条也解释了为什么「事件构造成功」≠「贴上去了」：")
            print("        KeySynthesizer 只能保证构造，投递是另一回事）")
        }
    }

    // MARK: - 第一层：捕获

    private static func checkCapture(textView: NSTextView) {
        print("\n① 捕获：选中 → AXSelectedText（走生产的 AXCapture.read）")
        let sample = "捕获验证样例文本"
        textView.string = sample
        textView.setSelectedRange(NSRange(location: 0, length: 3))
        pump(0.25)

        let started = CFAbsoluteTimeGetCurrent()
        let capture = AXCapture.read(startedAt: started)
        let expected = String(sample.prefix(3))

        if capture.text == expected {
            print("   ✅ 读到「\(capture.text ?? "")」"
                + "  role=\(capture.role ?? "?")  \(String(format: "%.1f", capture.latencyMS))ms")
        } else {
            failures += 1
            print("   ❌ 期望「\(expected)」，实际 \(capture.text.map { "「\($0)」" } ?? "nil")")
            print("      原因：\(capture.failureReason ?? "内容不符")")
        }

        // 空选区不该被当成「有内容」——这条规则错了会导致「一按中键出来个空的」
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        pump(0.2)
        let empty = AXCapture.read(startedAt: CFAbsoluteTimeGetCurrent())
        if empty.hasText {
            failures += 1
            print("   ❌ 空选区被当成了有内容（isUsable 规则失效）")
        } else {
            print("   ✅ 空选区正确识别为「无内容」")
        }

        // 「肉眼看不见的内容」也不算内容。这条是被 Chromium 教的（2026-10-04）：
        // 双击网页播放器/图片时它把「选中的是对象」报成 U+FFFC，肉眼不可见却不是空白，
        // 旧规则会把它收下 —— 症状是「双击视频进全屏，鼠标旁闪了已复制」。
        textView.string = "\u{FFFC}\u{FFFC} \u{200B}\u{00AD}"
        textView.setSelectedRange(NSRange(location: 0, length: (textView.string as NSString).length))
        pump(0.2)
        let invisible = AXCapture.read(startedAt: CFAbsoluteTimeGetCurrent())
        if invisible.hasText {
            failures += 1
            print("   ❌ 不可见内容（U+FFFC/零宽/软连字符）被当成了有内容"
                + "：\(invisible.text.map { "\($0.unicodeScalars.count) 个码位" } ?? "nil")")
        } else {
            print("   ✅ 不可见内容（U+FFFC/零宽/软连字符）正确识别为「无内容」")
        }
        textView.string = ""
    }

    // MARK: - 第二层：上屏

    private static func checkInjection(textView: NSTextView) {
        print("\n② 上屏：Paster.inject（**生产路径**，事件真的 post 到窗口系统）")
        let payload = "上屏" + String(repeating: "ab😀", count: 40)
        textView.string = ""
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        pump(0.25)

        // settle 给一点，让读回校验有意义（不影响控制流）
        let report = Paster.inject(payload, settle: 0.05)
        pump(0.5)

        let got = textView.string
        if got == payload {
            print("   ✅ 逐字一致（\(payload.count) 字符）  结果：\(Engine.describe(report.outcome))")
        } else if got.isEmpty {
            failures += 1
            print("   ❌ 一个字符都没到。结果：\(Engine.describe(report.outcome))")
        } else if got.count == payload.count {
            failures += 1
            print("   ❌ 长度对但内容不符（乱序/串位）")
        } else {
            failures += 1
            print("   ❌ 残缺 \(got.count)/\(payload.count)。结果：\(Engine.describe(report.outcome))")
        }

        // 同一次上屏不该出现两份——回落规则写错就会贴两次
        if got.count > payload.count {
            failures += 1
            print("   ❌ 内容比预期长——疑似**双重粘贴**（回落规则被破坏）")
        }
    }

    // MARK: - 第三层：中键全链路

    private static func checkMiddleClickLoop(textView: NSTextView, window: NSWindow) {
        print("\n③ 中键全链路：合成左键抬起 → 捕获 → 合成中键 → 吞掉并上屏")

        let engine = Engine(debounce: 0.2)
        guard engine.start() else {
            failures += 1
            print("   ❌ 引擎启动失败（tap 建不出来）")
            return
        }
        pump(0.3)

        // 3a. 放好选区，然后**只合成一次 leftMouseUp**。
        //     只发抬起、不发按下，是为了不去动 AppKit 的选区状态——
        //     而我们的 CaptureTap 只关心抬起。
        let sample = "中键链路验证文本"
        textView.string = sample
        textView.setSelectedRange(NSRange(location: 0, length: 4))
        pump(0.25)

        let probePoint = screenPoint(window: window, textView: textView)
        postMouse(.leftMouseUp, at: probePoint)
        pump(0.8)   // 去抖 200ms + AX 查询余量

        let afterCapture = engine.snapshot()
        if afterCapture.latestLength == sample.prefix(4).count {
            print("   ✅ 捕获入缓冲：\(afterCapture.latestLength ?? 0) 字符")
        } else {
            failures += 1
            print("   ❌ 没捕获到（缓冲里是 \(afterCapture.latestLength.map { "\($0) 字符" } ?? "空")）")
            engine.stop()
            return
        }

        // 3b. 清空控件（缓冲不受影响），合成中键，看它是否被吞掉并上屏。
        textView.string = ""
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        pump(0.25)

        postMouse(.otherMouseDown, at: probePoint, button: .center)
        postMouse(.otherMouseUp, at: probePoint, button: .center)
        pump(0.8)

        let afterPaste = engine.snapshot()
        let got = textView.string
        let expected = String(sample.prefix(4))

        if got == expected {
            print("   ✅ 中键被吞掉并上屏：\(got)")
        } else {
            failures += 1
            print("   ❌ 期望「\(expected)」，实际 \(got.isEmpty ? "空" : "「\(got)」")")
        }
        if afterPaste.pastes != afterCapture.pastes + 1 {
            failures += 1
            print("   ❌ 上屏计数没增加（\(afterCapture.pastes) → \(afterPaste.pastes)）"
                + "——中键可能没被接管，或门禁拦下了")
        }

        engine.stop()
    }

    /// 等用户把辅助功能权限打开。
    ///
    /// 为什么要等而不是「提示完就退出」：TCC 的授权是系统异步落实的，进程如果
    /// 立刻死掉，用户刚勾的那一下未必落到这个 bundle 上（我就是这么踩的：权限
    /// 明明开了，每次跑仍然报未授权）。
    private static func waitForTrust(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if AXAccess.isTrusted { return true }
            // 转 run loop 而不是 sleep：保持进程活着且可响应
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.25))
        }
        return AXAccess.isTrusted
    }

    // MARK: - 经 app bundle 运行

    /// 找不到 bundle 时的退出码。与 1/2/3 都不冲突：它说的是「跑法不对」。
    static let exitNeedsBundle: Int32 = 4

    private static func runInsideBundle() -> Int32 {
        guard let bundle = locateBuildBundle() else {
            print("""

            ⏭️  需要经 app bundle 运行（只有这个自检需要，产品不需要）。

                本机实测：**只有 active app 的窗口能成为 key window**，而裸可执行文件
                永远激活不了自己（isActive 恒为 false）。而「粘贴进聚焦输入框」这一层
                必须有 key window 才验得了 —— 这就是它要 bundle 的原因。

                ⚠️ 但**产品 `midpaste run` 不需要 bundle**：它贴进的是你当前聚焦的那个
                   app，自己从不需要 key window，而从终端启动的裸二进制**已经继承了
                   辅助功能权限**。想直接试真机效果，别走这里：

                     ./.build/debug/midpaste run --verbose
                     # 然后在 Safari 里选一段字 → 点进任意输入框 → 按中键

                这条自检的价值是「失败时能指到具体哪一层」，它需要先打包 + 一次授权：

                  ./scripts/build-app.sh
                  ./.build/debug/midpaste verify

            """)
            return exitNeedsBundle
        }

        let reportPath = NSTemporaryDirectory() + "midpaste-verify-\(getpid()).txt"
        try? FileManager.default.removeItem(atPath: reportPath)
        try? FileManager.default.removeItem(atPath: reportPath + ".exit")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // --lock-held-by-parent：单实例锁已经由外面那个实例拿着了，内层不要再取一次
        // （flock 是按打开的文件描述记的，内层取会失败，而外层正等着内层退出）。
        process.arguments = [
            "-W", "-n", bundle.path,
            "--args", "verify", "--report", reportPath, "--lock-held-by-parent",
        ]
        do {
            try process.run()
        } catch {
            print("❌ 无法启动 \(bundle.path)：\(error.localizedDescription)")
            return exitNeedsBundle
        }
        process.waitUntilExit()

        // `open -W` 正常会等到 app 退出，但报告落盘再快也可能晚一拍。
        // 上限定得比内层等待授权的时间（60s）宽，否则用户在授权时外层先放弃了。
        var waited: Double = 0
        while !FileManager.default.fileExists(atPath: reportPath + ".exit"), waited < 120 {
            usleep(200_000)
            waited += 0.2
        }

        guard
            let report = try? String(contentsOfFile: reportPath, encoding: .utf8),
            let codeText = try? String(contentsOfFile: reportPath + ".exit", encoding: .utf8),
            let code = Int32(codeText.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            print("❌ 经 app bundle 运行后没能取回报告。")
            print("   看一下 \(reportPath) 和它旁边的 .exit 文件。")
            return exitNeedsBundle
        }

        print(report, terminator: "")
        return code
    }

    /// 找 `build/MidPaste.app`。裸可执行文件通常在 `.build/debug/`，包根在两级之上，
    /// 所以不能只看当前目录——用户很可能在包根跑，也可能不在。
    private static func locateBuildBundle() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = [
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("build/MidPaste.app")
        ]
        // 从可执行文件所在目录逐级向上找
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            .deletingLastPathComponent()
        if !dir.isFileURL { dir = URL(fileURLWithPath: fm.currentDirectoryPath) }
        for _ in 0..<5 {
            candidates.append(dir.appendingPathComponent("build/MidPaste.app"))
            dir = dir.deletingLastPathComponent()
        }
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path) }
    }

    // MARK: - 工具

    /// Cocoa 坐标（原点在**主屏左下角**，y 向上）→ Quartz 全局坐标
    /// （原点在**主屏左上角**，y 向下）。
    ///
    /// 关键是：这是一次关于**主屏上边缘**的全局翻转，所以要用**主屏**高度，
    /// 不能用窗口所在那块屏的高度。多显示器下用错高度会把合成事件发到错误的
    /// 位置——而合成鼠标事件落到别处是危险的，不只是测试失败。
    /// 主屏 = `NSScreen.screens[0]`，它的 frame 原点就是 (0, 0)。
    private static func screenPoint(window: NSWindow, textView: NSTextView) -> CGPoint {
        let inWindow = textView.convert(NSPoint(x: 8, y: textView.bounds.midY), to: nil)
        let cocoa = window.convertPoint(toScreen: inWindow)
        let mainScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: cocoa.x, y: mainScreenHeight - cocoa.y)
    }

    private static func postMouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton = .left) {
        guard let event = CGEvent(
            mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button
        ) else { return }
        event.post(tap: .cghidEventTap)
    }

    private static func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }
}
