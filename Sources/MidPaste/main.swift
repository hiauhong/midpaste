import AppKit
import ApplicationServices
import Foundation
import MidPasteAX
import MidPasteCore

// MidPaste 的 M1 运行器。
//
// M1 的目标只有一条：**真实中键把最近一次捕获上屏到焦点输入框，且全程不碰系统剪贴板。**
// 菜单栏 UI 是 M2 的事；在那之前这个进程是前台 CLI——好处是权限归属于启动它的
// 终端（TCC 身份问题少一层），调试也直接看得到日志。

let usage = """
MidPaste · M1 运行器

用法:
  midpaste run [选项]       开着它，选中即捕获，中键即粘贴
        --menubar         菜单栏常驻（状态栏图标 + 缓冲区状态 + 清空/退出）
        --pill-duration MS  鼠标旁提示显示多久，默认 2000
        --no-clipboard-fallback
                          关掉 ⌘C 兜底（默认开）。开了之后**只在拖拽/双击这类
                          可能真的选中了东西的手势上**才会去动剪贴板
        --no-four-finger-tap
                          关掉「四指轻点 = 粘贴」（默认开）。这条触发方式要读私有
                          MultitouchSupport 框架（macOS 不把四指轻点当事件发出来），
                          拿不到数据时会自己降级并在日志里说明
        --debounce MS     去抖窗口，默认 200
        --verify-paste    上屏后停顿一下再读回校验（只影响日志，多 25ms）
        --verbose         打印门禁与捕获的细节
  midpaste selfcheck        进程内验证分块上屏路径逐字保真（不需要权限/焦点）
  midpaste fallback-probe   直接测 ⌘C 兜底那一层：读当前选区，并检查剪贴板有没有复原
                            （不需要 AX 失明的 app，用任意能选字的 app 就能验）
  midpaste login-item [on|off|status]
                           开机自启（默认 status）。菜单里也有同一个开关
  midpaste icon-picker [名字...]
                            **在真实菜单栏里**同时摆出候选图标，点哪个用哪个
                            （不给名字就用一组常用的）
  midpaste pill-preview [--at x,y]
                            看一眼鼠标旁的提示长什么样（两种状态各显示一次后退出）
  midpaste verify           **端到端验证**：自建窗口，逐层验证 捕获 / 上屏 / 中键全链路
                            （需要解锁的桌面；锁屏时会明确跳过而不是假装通过）
  midpaste doctor [--prompt] 权限与环境自检
  midpaste contract         打印三条契约的当前落实情况

单实例: run 与 verify 互斥——同时只有一个实例能占用事件流。第二个会拒绝启动，
        并告诉你是谁在跑（判据是 flock：进程一死内核自动释放，不会留下僵尸锁）。

终止: Ctrl+C
运行时: 给它发 SIGUSR1（kill -USR1 <pid>）可随时打印缓冲区状态
"""

var argv = Array(CommandLine.arguments.dropFirst())
// 双击 .app 时命令行是**空的**——那是人在启动它，不是脚本。
// 以前这里直接打 usage 然后 exit(2)，用户看到的就是"双击没反应"，
// 连它到底跑没跑都不知道（TCC 授权时尤其误导）。
// 所以：bundle 里空参数 → 菜单栏模式；裸二进制空参数 → 仍然打 usage（脚本要拿用法）。
if argv.isEmpty,
   Bundle.main.bundleIdentifier != nil,
   Bundle.main.bundlePath.hasSuffix(".app") {
    argv = ["run", "--menubar"]
}
guard let command = argv.first else {
    print(usage)
    exit(2)
}
let rest = Array(argv.dropFirst())

func hasFlag(_ name: String) -> Bool { rest.contains(name) }
func option(_ name: String) -> String? {
    guard let i = rest.firstIndex(of: name), i + 1 < rest.count else { return nil }
    return rest[i + 1]
}

switch command {
case "selfcheck":
    exit(SelfCheck.run() ? 0 : 1)

case "verify":
    // --report 是给「经 bundle 重跑」那条路用的：`open` 会吞掉 stdout、也不回传
    // 退出码，所以 bundle 内的实例把报告写文件，外面的实例读回来再打印。
    // --lock-held-by-parent 同理：外层实例已经替这段验证拿了单实例锁，
    // 内层再取一次会把自己挡在门外（外层正 waitUntilExit 等它）。
    exit(Verify.run(
        reportPath: option("--report"),
        lockHeldByParent: hasFlag("--lock-held-by-parent")
    ))

case "login-item":
    // 同一个功能也开一个命令行入口：菜单里点不方便脚本化，测试也需要它。
    switch rest.first ?? "status" {
    case "on", "enable":
        do {
            try LoginItem.enable()
            print("✅ 已开启。自启目标：\(LoginItem.targetDescription)")
            print("   ⚠️ 首次需要给它授一次辅助功能权限，否则自启起来的实例读不到选区。")
        } catch {
            print("❌ 开启失败：\(error)")
            exit(1)
        }
    case "off", "disable":
        LoginItem.disable()
        print("✅ 已关闭（LaunchAgent 已卸载并删除）")
    default:
        print("开机自启：\(LoginItem.isEnabled ? "已开启" : "未开启")")
        print("  自启目标：\(LoginItem.targetDescription)")
        if let blocker = LoginItem.blocker() { print("  ⚠️ 现在开不了：\(blocker)") }
        print("  plist：\(LoginItem.plistURL.path)")
    }

case "icon-picker":
    // 默认摆这几个；也可以自己点名，例如 `icon-picker m-wide zhong-thin`
    let picked = Array(argv.dropFirst()).filter { !$0.hasPrefix("--") }
    // 先绑成局部量再 run()：run() 内部会把 self 存进 NSMenuItem.target（weak），
    // 写成 `IconPicker(...).run()` 编译器会警告「weak 引用永远是 nil」。实测那只是
    // 误报（run() -> Never，接收者在整个调用期间活着），但 -c release 下会刷出来，
    // 绑一下就没噪音了。
    let picker = IconPicker(names: picked.isEmpty
        ? ["m-wide", "monogram-m", "m-thin", "target-thin", "mouse-wheel-pill", "zhong-thin"]
        : picked
    )
    picker.run()

case "fallback-probe":
    exit(runFallbackProbe())

case "pill-preview":
    runPillPreview(quartzAt: parsePoint(option("--at")))

case "contract":
    printContract()

case "doctor":
    if hasFlag("--prompt") {
        let granted = AXAccess.promptForTrust()
        print(granted ? "已授权。" : "仍未授权——去系统设置里勾上你的终端 app，然后重跑。")
        print()
    }
    runDoctor()

case "run":
    Log.shared.verbose = hasFlag("--verbose")
    let debounceMS = option("--debounce").flatMap(Double.init) ?? 200

    let pillMS = option("--pill-duration").flatMap(Double.init) ?? 2000
    let engine = Engine(debounce: debounceMS / 1000, pillDuration: pillMS / 1000)
    engine.clipboardFallbackEnabled = !hasFlag("--no-clipboard-fallback")
    engine.fourFingerTapEnabled = !hasFlag("--no-four-finger-tap")
    if hasFlag("--verify-paste") { engine.verifySettle = 0.025 }

    let menubarMode = hasFlag("--menubar")

    // 单实例：`run` 与 `verify` 互斥（两者都装 session event tap，详见 SingleInstance）。
    // 取锁放在**装菜单栏、建引擎之前**——被拒绝时不该留下半启动状态。
    // 退出码 2 = 前置条件不满足（和 verify 的语义一致：可以修，不是 bug）。
    guard SingleInstance.acquireOrRefuse(mode: menubarMode ? "run --menubar" : "run") else {
        exit(2)
    }

    // 菜单栏模式：**先装菜单栏，再谈权限**。
    //
    // 顺序很要紧。没权限时直接退出的话，用户登录后只会看到"少了个图标"，
    // 完全不知道发生了什么；而这个 app 最常见的没权限场景恰恰就是开机自启
    // （launchd 拉起的实例没有终端那个父身份，必须给 bundle 单独授一次权）。
    // 所以图标照常出现，菜单里直接写着"需要辅助功能权限 / 打开设置"。
    if menubarMode {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let bar = MenuBar(engine: engine)
        bar.install()
        installSignalHandlers(engine: engine, testHooks: hasFlag("--test-hooks"))
        printBanner(debounceMS: debounceMS, menubar: true)

        if AXAccess.isTrusted {
            _ = engine.start()
        } else {
            Log.shared.log("没有辅助功能权限 —— 图标先出现，等你在菜单里授权")
            // 轮询等授权：用户不用重启，勾上就自己开始工作
            //
            // 不把 Timer 存进变量：run loop 自己会持有它（这一步是重复计时器，
            // 由 run loop 保活），而闭包强捕获 timer 参数、靠 invalidate() 打破。
            // 之前那个 `var poll: Timer?` 写了却从没被读过，编译器每次都警告。
            _ = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { timer in
                // 未授权这段轮询顺便盯着角标：授权是异步落实的，勾上之后
                // 这里会自己把角标撤掉、开始监听（不用重启进程）
                bar.updateBadge()
                guard AXAccess.isTrusted else { return }
                timer.invalidate()
                Log.shared.log("权限已到手，开始监听")
                _ = engine.start()
                bar.permissionGranted()
            }
        }
        app.run()
    }

    // 无菜单栏（前台/脚本）模式：没权限就直说并退出——没有界面可以慢慢提示
    if !AXAccess.isTrusted {
        FileHandle.standardError.write(Data(permissionGuidance().utf8))
        exit(1)
    }
    guard engine.start() else {
        FileHandle.standardError.write(Data("❌ 无法创建事件 tap（通常是权限问题）。\n".utf8))
        exit(1)
    }
    installSignalHandlers(engine: engine, testHooks: hasFlag("--test-hooks"))
    printBanner(debounceMS: debounceMS, menubar: false)
    CFRunLoopRun()

default:
    print("未知子命令: \(command)\n")
    print(usage)
    exit(2)
}

// MARK: -

/// AX 命中测试：问「这个点底下的元素属于谁」。
///
/// 用它来证 `ignoresMouseEvents` 真的生效——如果 pill 会拦截点击，
/// 这里命中的就会是我们自己，而不是底下那个 app。
func hitTestOwner(quartz: CGPoint, mainHeight: CGFloat) -> String {
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(
        AXAccess.systemWide(), Float(quartz.x), Float(quartz.y), &element
    ) == .success, let element else { return "（命中不到任何元素）" }

    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
    var ref: CFTypeRef?
    AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &ref)
    let mine = pid == getpid() ? " ⚠️ 这是我们自己（说明 pill 拦住了点击）" : ""
    return "\(bundle) [\(ref as? String ?? "?")]\(mine)"
}

/// 直接测 ⌘C 兜底那一层，不经过事件 tap。
///
/// 为什么要这个：兜底是新加的唯一一处会碰剪贴板的地方，而它的正确性有两半——
/// 「取到了选中的内容」和「剪贴板复原了」。这两半都值得单独验，而且**不需要
/// AX 失明的 app**：在任意能选字的 app 里全选一段，就能走完整条路。
func runFallbackProbe() -> Int32 {
    guard AXAccess.isTrusted else {
        print("❌ 没有辅助功能权限")
        return 2
    }
    let fallback = ClipboardFallback()
    let sentinelBefore = fallback.currentPlainText()

    print("剪贴板哨兵（探测前）：\(sentinelBefore ?? "nil")")
    let text = fallback.captureSelection()
    let sentinelAfter = fallback.currentPlainText()

    print("取到的选区内容：\(text.map { "「\($0)」（\($0.count) 字符）" } ?? "nil")")
    let restored = sentinelBefore == sentinelAfter
    print("剪贴板复原：\(restored ? "✅ 和探测前一致" : "❌ 变成了「\(sentinelAfter ?? "nil")」")")

    if text == nil {
        print("""
        ⚠️ 没取到内容。多半是当前焦点处没有可复制的东西——
           先在某个能选字的 app 里选中一段文字再跑这个命令。
        """)
        return 1
    }
    return restored ? 0 : 1
}

/// 没权限时该怎么做——**要认身份**。
///
/// 授权对象取决于进程的 TCC 身份：裸二进制是"启动它的那个终端"，
/// 而 app bundle（以及被 launchd 拉起时）是 **bundle 自己**。
/// 一开始我只会说"去授权你的终端"，在自启场景下完全是错的——用户会去勾一个
/// 根本不相关的 app，然后发现还是不行。
/// 启动横幅。菜单栏模式下 stdout 会进日志，一样有用。
func printBanner(debounceMS: Double, menubar: Bool) {
    print("MidPaste 运行中\(menubar ? "（菜单栏常驻）" : "")")
    print("  去抖      \(Int(debounceMS))ms")
    print("  契约      默认不碰系统剪贴板（上屏永不用 ⌘V）")
    print("  用法      任意 app 里选一段文字 → 在输入框里按鼠标中键")
    print("  退出      Ctrl+C；缓冲区可以随时 `kill -USR1 \(getpid())` 查看")
    let noFallback = Config.load().noClipboardFallbackFor
    if !noFallback.isEmpty {
        print("  ⌘C 兜底豁免  \(noFallback.joined(separator: ", "))")
    }
    print("  自启      \(LoginItem.isEnabled ? "已开启" : "未开启")"
        + "（自启目标 \(LoginItem.targetDescription)）")
    print(String(repeating: "─", count: 64))
}

func permissionGuidance() -> String {
    let inBundle = Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app")
    let who = inBundle ? "MidPaste" : "你的终端（Terminal / iTerm / Ghostty）"
    return """

    ❌ 没有辅助功能权限，MidPaste 读不到任何东西。

       要授权的对象是：**\(who)**
       位置：系统设置 → 隐私与安全性 → 辅助功能

       \(inBundle
           ? "（这里是 app bundle，TCC 身份算在它自己头上——调试期间重新打包会换 cdhash，授权就对不上了，要重新勾一次。）"
           : "（这里是裸二进制，TCC 身份算在**启动它的那个 app** 头上，所以授权的是终端，不是 midpaste 这个文件。）")

       也可以跑 `midpaste doctor --prompt` 弹系统引导。

    """
}

func parsePoint(_ raw: String?) -> CGPoint? {
    guard let parts = raw?.split(separator: ",").compactMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
          parts.count == 2 else { return nil }
    return CGPoint(x: parts[0], y: parts[1])
}

/// 看一眼 pill 长什么样：不启动引擎、不碰鼠标事件，只在给定位置把两种状态各显示一次。
///
/// 用于检查图标的实际显示效果。
/// 而且它顺便验证了两条硬约束：面板出现时前台 app 不变（没抢焦点）、
/// 底下那层照样能点（`ignoresMouseEvents`）。
func runPillPreview(quartzAt: CGPoint?) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)   // 不进 Dock、不抢前台
    app.finishLaunching()

    let pill = Pill(duration: 2.0)
    let mainHeight = NSScreen.screens.first?.frame.height ?? 0

    // 命令行按 Quartz 坐标（左上原点）收，和 screencapture 一致；Cocoa 是左下原点
    let cocoa = quartzAt.map { CGPoint(x: $0.x, y: mainHeight - $0.y) }
    let anchorCocoa = cocoa ?? NSEvent.mouseLocation
    let anchorQuartz = CGPoint(x: anchorCocoa.x, y: mainHeight - anchorCocoa.y)

    print("两种状态依次显示（各 2 秒）。锚点：Quartz \(Int(anchorQuartz.x)),\(Int(anchorQuartz.y))")
    // 面板落在锚点右下方，给一段足够覆盖它的截图区域
    let region = "\(Int(anchorQuartz.x)),\(Int(anchorQuartz.y - 10)),220,90"
    print("想看的话：screencapture -x -R\(region) /tmp/pill.png")
    print("前台 app 应当始终不变（面板不抢焦点）：\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")")

    let frame = pill.show(.copied, at: anchorCocoa)
    // 面板中心（Cocoa）→ Quartz
    let midCocoa = CGPoint(x: frame.midX, y: frame.midY)
    let midQuartz = CGPoint(x: midCocoa.x, y: mainHeight - midCocoa.y)
    print("面板 frame(Cocoa) = \(frame)")
    print("面板中心命中测试：\(hitTestOwner(quartz: midQuartz, mainHeight: mainHeight))")
    print("  ↑ 应当命中底下的 app；如果命中我们自己，说明 ignoresMouseEvents 没生效")

    // 最关键的一条：焦点有没有被抢走。
    // 面板一旦成为焦点元素，粘贴目标就变成它自己——中键会往面板里贴字。
    if let el = AXRead.focusedElement().element {
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        var ref: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &ref)
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
        let bad = pid == getpid() ? "  ⚠️⚠️ 焦点被我们自己抢了——粘贴目标会丢失" : "  ✅ 不是我们"
        print("当前焦点元素：\(bundle) [\(ref as? String ?? "?")]\(bad)")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { pill.show(.pasted, at: anchorCocoa) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5.2) {
        print("前台 app 仍然是：\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")")
        exit(0)
    }
    app.run()
}

/// 信号源必须被持有，否则会被立刻释放、处理器再也不会触发。
///
/// 用**类型属性**而不是 `main.swift` 的顶层变量，理由是踩过：
/// 顶层变量是在 main 的语句序列里**按顺序**初始化的，在它那一行被执行之前
/// 访问它拿到的是未初始化内存——实测直接 SIGSEGV（`Array.append` 里炸），
/// 而且编译器一个字都不报。类型属性走 `swift_once` 懒初始化，没有这个坑。
final class SignalRetainer {
    static var sources: [DispatchSourceSignal] = []
}

/// 用 `DispatchSourceSignal` 而不是 `signal()`：后者的处理器是 C 函数指针，
/// **不能捕获上下文**（编译器直接报错），而且回调里只能调异步信号安全的函数
/// （`print` 都不是）。前者把回调放进正常队列，能干普通的事。
func installSignalHandlers(engine: Engine, testHooks: Bool) {
    func install(_ sig: Int32, _ body: @escaping () -> Void) {
        signal(sig, SIG_IGN)   // 先关掉默认行为，否则进程会被直接干掉
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler(handler: body)
        source.resume()
        SignalRetainer.sources.append(source)
    }

    install(SIGINT) {
        print("\n退出。")
        exit(0)
    }
    install(SIGTERM) { exit(0) }

    // 测试钩子：SIGUSR2 = 立刻捕获一次，SIGWINCH = 把缓冲内容贴进当前焦点。
    // 用来在没有鼠标事件注入的情况下分别验「捕获」与「上屏」两段。
    // （macOS 没有 SIGUSR3；SIGWINCH 对后台进程无副作用，拿来当第二个通道。）
    if testHooks {
        install(SIGUSR2) {
            FileHandle.standardError.write(Data("[test-hook] SIGUSR2 → 强制捕获\n".utf8))
            engine.forceCapture()
        }
        install(SIGWINCH) {
            FileHandle.standardError.write(Data("[test-hook] SIGWINCH → 强制上屏\n".utf8))
            engine.forcePaste()
        }
    }

    // 没有窗口的进程要「看一眼现在缓冲里是什么」，最省事的就是信号 + stderr。
    // 比为了一个 status 子命令去搞一套 IPC 划算得多。
    install(SIGUSR1) {
        let snapshot = engine.snapshot()
        let latest = snapshot.latestLength.map { "\($0) 字符" } ?? "空"
        var lines = [
            "",
            "── 缓冲区状态 ──",
            "  最近一次:   \(latest)"
                + (snapshot.latestSource.map { "  ← \($0)" } ?? ""),
            "  历史条数:   \(snapshot.historyCount)",
            "  累计捕获:   \(snapshot.captures)",
            "  累计粘贴:   \(snapshot.pastes)",
            "  门禁缓存:   光标role=\(snapshot.cursorRole ?? "nil")"
                + " 焦点可写=\(snapshot.editable.map { $0 ? "是" : "否" } ?? "说不清")"
                + (snapshot.factsAge.map { String(format: " (%.1fs 前)", $0) } ?? " (从未刷新)"),
        ]
        if snapshot.latestLength == nil {
            lines.append("  （还没捕获到东西——去选一段文字试试）")
        }
        if !snapshot.axProfiles.isEmpty {
            lines.append("")
            lines.append("  ── 各 app 的 AX 观察（自适应就是靠它）──")
            for entry in snapshot.axProfiles {
                let p = entry.profile
                let budget = AXRetryPolicy.budget(for: p)
                let verdict: String
                switch budget {
                case AXRetryPolicy.blindBudget: verdict = "判定失明 → 只试 1 次、不等"
                case AXRetryPolicy.probationBudget: verdict = "观察期 → 2 次 × 0.15s"
                default: verdict = "懒加载但通 → 6 次 × 0.25s"
                }
                let needFallback = AXRetryPolicy.allowsClipboardFallback(for: p) ? "要兜底" : "不必兜底"
                lines.append("    \(entry.bundle.padding(toLength: 28, withPad: " ", startingAt: 0))"
                    + "读到位 \(p.textCaptures) / 连续失败 \(p.consecutiveFailures)"
                    + "  → \(verdict)、\(needFallback)")
            }
        }
        FileHandle.standardError.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }
}

func runDoctor() {
    print("MidPaste · 环境自检")
    print(String(repeating: "─", count: 56))
    print("辅助功能权限: \(AXAccess.isTrusted ? "✅ 已授予" : "❌ 未授予")")
    print("平台:         macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    if let front = NSWorkspace.shared.frontmostApplication {
        print("当前前台:     \(front.localizedName ?? "?") [\(front.bundleIdentifier ?? "?")]")
    }

    let running = CompetingTools.running
    if running.isEmpty {
        print("同类工具:     未发现（中键不会被抢）")
    } else {
        print("同类工具:     ⚠️ 正在运行 \(running.joined(separator: ", "))")
        print("              它们也会抢中键，务必先退出，否则行为不可预测。")
    }

    if SessionInfo.isScreenLocked {
        print("会话状态:     ⏭️ 屏幕锁着（窗口拿不到焦点；Secure Input 通常也是开的）")
    }
    // 四指轻点是额外的触发方式：探一下私有框架在不在，好让「四指怎么不管用」
    // 这类问题有个当场能看的答案（而不是去猜）。
    print("四指轻点:     \(MultitouchReader.probe().description)")
    print("              （读私有 MultitouchSupport 框架；不可用只影响这一个手势，中键不受影响）")
    print(String(repeating: "─", count: 56))
}

func printContract() {
    print("MidPaste 的三条契约，以及它们在代码里的落实处")
    print(String(repeating: "─", count: 72))
    print("""
    ① 默认永不读写系统剪贴板
       · 上屏只有两级：Unicode 键盘事件 / AX 直写（InjectionPlanner.channelOrder）
       · 没有 ⌘V 那一级 —— 所以不存在「临时占用剪贴板再恢复」的竞态
       · 唯一的例外是 ⌘C 兜底，全仓只允许一个文件碰剪贴板：
         Sources/MidPaste/ClipboardFallback.swift
         —— ContractTests 扫源码守着，并把例外数量**钉死为 1**：想加第二个
            碰剪贴板的文件，必须先改那条断言（改的时候就会被问一句为什么）
       · 兜底在两种情况下生效：**观察得出 AX 读不到**（微信、kitty 这类；名单自动
         维护、会自愈，落在 ~/.local/state/midpaste/ax-profiles.json，里面只有
         bundle id 和计数，**没有任何一个字符来自你的选区**），以及**AX 读到了但
         结构上不保真**——拿选区范围长度当尺子一量发现短了（实测飞书：211 vs 真值
         220，段内软换行被 Chromium 的 AXSelectedText 拍平）。判据在
         MidPasteCore/SelectionReadChoice.swift，一样不依赖 app 名单。
         另有一个逃生口：config.json 的 `preferClipboardFor` 可以指定某个 app
         「宁可动剪贴板也要拿全」
       · 兜底上面还套着手势门禁：只在拖拽过 / 双击 / 三击这类**可能真的选中了东西**
         的手势上触发（单击放光标不算）；恢复前重查 changeCount，你正好自己复制了
         东西就放弃恢复，绝不覆盖你刚复制的
       · 整个兜底可以关掉：--no-clipboard-fallback

    ② ⌘C/⌘V 与中键粘贴互不干扰
       · 捕获只读 AX：`selectedText` / 按选区范围读 / text marker 三条里挑
         **长度对得上选区范围**的那条（SelectionReadChoice）；⌘C 仅限①那两处例外，
         且那一下不是你在按
       · **捕获只收文字**：三条读法要的都是字符串，不读图片 / 文件 / 对象；
         Chromium 把「选中的是对象」报成的 U+FFFC 按不可见丢弃。富文本 flavor
         （RTF/HTML）有意不做——第二缓冲区里只有纯文本，贴出去的就是你选中的那段字
       · **中键要贴就贴进输入框**：门禁否决的那一下原样放行——浏览器里落在链接/
         封面上的中键就是「开新标签页」，我们不粘贴，也不把它吞掉。标签页 / 按钮
         同理（中键关标签页还得能用），其它 app 行为一致。判据见 MiddleClickGate
       · 读不到就老实读不到——覆盖率数据比假成功值钱

    ③ 只在内存里，退出即清
       · 缓冲是 SelectionBuffer（纯值类型，没有持久化路径）
       · 不落盘、不建索引。落盘的只有**本机运行元数据**，两类，都不含选区内容：
         ①的 AX 观察名单（bundle id + 计数），以及单实例锁（pid + 模式 + 启动时间）

    另有一条硬约束：事件 tap 回调里绝不做 AX 查询（会拖到被系统停掉 tap）。
    中键要用的 AX 事实在左键按下/抬起时异步缓存，中键只读内存。

    关于额外的触发方式「四指轻点」：macOS 不把这个手势当成事件发出来（多指手势在
    系统手势层就被消费了），所以它只能读**私有** MultitouchSupport 框架，拿「手指数
    + 时刻」——触点里的坐标一个都不读。它是**可选**触发器：框架拿不到数据时自己降级，
    日志与菜单里明说，中键那条主路完全不受影响。
    """)
    print(String(repeating: "─", count: 72))
}
