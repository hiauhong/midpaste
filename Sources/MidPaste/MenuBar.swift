import AppKit
import Foundation
import MidPasteAX
import MidPasteCore
import Sparkle

/// 保持主图标为模板图；警告单独绘制并让点击穿透到菜单按钮。
private final class StatusWarningOverlay: NSView {
    var iconSize = NSSize(width: 18, height: 18)

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let warning = "⚠️" as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
        let size = warning.size(withAttributes: attributes)
        let iconRight = (bounds.width + iconSize.width) / 2
        let iconBottom = (bounds.height - iconSize.height) / 2
        warning.draw(at: NSPoint(x: iconRight - size.width + 2, y: max(0, iconBottom - 2)),
                     withAttributes: attributes)
    }
}

/// M2：菜单栏常驻。
///
/// 这个类型存在的理由不只是「好看」——它解决两个正确性问题：
///
/// 1. **没有反馈就会静默贴错内容。** 捕获失败（app 不给 AX 选区）时缓冲区会一直
///    留着旧内容，中键就把旧的贴出去。菜单栏上常驻显示「缓冲区里是什么」是唯一
///    能让用户发现这件事的通道。
/// 2. **得知道它在跑。** 之前是终端里一个前台进程，关掉就没了、也没任何迹象。
///
/// 图标**始终是 template**：菜单栏该用黑墨还是白墨，只有系统知道——它按壁纸顶部 /
/// 全屏内容的明暗上色。我们自己判断就必然出错：2026-10-30 启动时、10-31 失焦后，
/// `button.effectiveAppearance` 都会报 `VibrantLight`（系统浅色模式），而菜单栏
/// 实际是深色，于是图标被画成黑色。两次反色 bug 都是这一条假设造成的。
///
/// 主图标保持 template；未授权时以独立子视图在右下角叠彩色 ⚠️。
final class MenuBar: NSObject, NSMenuDelegate {
    /// 必须持有。调用方（main.swift）里它只是局部变量，而 `-O` 下局部变量可能在
    /// 最后一次使用后就被释放 —— 菜单栏图标会当场消失，且没有任何报错。
    /// 类型属性活到进程结束，没有这个坑。
    static var current: MenuBar?

    private var statusItem: NSStatusItem?
    private var warningOverlay: StatusWarningOverlay?
    private let engine: Engine
    /// 自动更新。必须强引用：控制器释放了，定时检查也就停了。
    /// 检查开关与频率由 Info.plist 的 SUEnableAutomaticChecks 控制（默认每天一次）。
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
    /// 当前是否挂着 ⚠️。只在权限状态真的翻转时才动按钮，免得每 2 秒重新排版一次。
    private var showsWarning = false

    init(engine: Engine) {
        self.engine = engine
        super.init()
    }

    /// 权限到手之后由 Engine 的轮询调用，把菜单从"要授权"切回正常状态。
    func permissionGranted() {
        refresh()
    }

    func install() {
        MenuBar.current = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = item.button {
            if let icon = IconLoader.menuBarIcon() {
                // 保持 template：颜色是系统按**真实**菜单栏明暗给的。
                // 别在这里自己上色——`effectiveAppearance` 在 app 不活跃时是错的。
                button.image = icon
                button.imagePosition = .imageOnly
            } else {
                // 加载不到图标就退回文字 —— 看不见的菜单栏项比丑的糟糕得多
                button.title = "MP"
                Log.shared.log("⚠️ 菜单栏图标加载失败，退回文字标题")
            }
            // 有意**不设** toolTip：菜单栏图标的悬浮提示在 macOS 上会残留——点开菜单后
            // 它还挂在那排图标下面。而它本来要说的那句话，菜单第一项已经写了。
        }

        item.menu = NSMenu()
        item.menu?.delegate = self
        statusItem = item
        updateBadge()
        refresh()
    }

    /// 未授权时把彩色 ⚠️ 叠在图标右下角。
    ///
    /// 图标本身不承担「它在不在跑」——它常驻，一直在。要它承担的是**权限状态**：
    /// 没有辅助功能权限时，中键什么都不会发生，而用户没有任何别的线索
    /// （菜单要点开才看得见、终端日志更不会看）。
    ///
    /// 子视图曾在 2026-10-31 的测试中使图标变淡，需在实际菜单栏留意。
    func updateBadge() {
        guard let button = statusItem?.button else { return }
        // 图标加载失败时标题已经退回 "MP"，那种情况不改排版
        guard button.image != nil else { return }
        let warning = !AXAccess.isTrusted
        guard warning != showsWarning else { return }
        showsWarning = warning
        if warning {
            let overlay = StatusWarningOverlay(frame: button.bounds)
            overlay.iconSize = button.image?.size ?? NSSize(width: 18, height: 18)
            overlay.autoresizingMask = [.width, .height]
            button.addSubview(overlay)
            warningOverlay = overlay
        } else {
            warningOverlay?.removeFromSuperview()
            warningOverlay = nil
        }
    }

    // MARK: - 菜单

    /// 每次打开菜单时重建，保证显示的是**此刻**的状态。
    /// 比定时刷新省事，也不会展示过期信息。
    func menuWillOpen(_ menu: NSMenu) {
        // 打开菜单**不会**让我们变成前台（只有点条目才会），所以这一刻正是记下
        // 「用户上一个 app」的时机——点历史条目时要把它请回来才贴得进去。
        engine.rememberPasteTarget()
        refresh()
    }

    private func refresh() {
        updateBadge()
        guard let menu = statusItem?.menu else { return }
        menu.removeAllItems()

        // 没权限时，菜单的首要任务不是显示缓冲区，而是告诉用户去点哪里授权。
        // 否则自启起来图标在、功能全无，用户完全不知道为什么。
        if !AXAccess.isTrusted {
            let warn = NSMenuItem(title: "⚠️ 需要辅助功能权限", action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)

            // 与 chord / TextSync 同一个入口名：具体三步由 `PermissionGuide` 的弹窗解释，
            // 菜单里不塞长句（菜单项太长反而不好读）
            let open = NSMenuItem(
                title: "去授权…",
                action: #selector(openAccessibilitySettings), keyEquivalent: ""
            )
            open.target = self
            menu.addItem(open)

            menu.addItem(.separator())
            addCheckForUpdatesItem(to: menu)
            menu.addItem(.separator())
            let quitItem = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
            quitItem.target = self
            menu.addItem(quitItem)
            return
        }

        let snap = engine.snapshot()

        // 最近几次复制：**直接摊在菜单最上面**，点一条即上屏。
        //
        // 不做二级菜单（藏一层反而不好点），也不要
        // 「缓冲区：N 字符」那行（内容本身就在下面列着，那行没信息量）。
        // 缓冲为空时这里一项都不加，菜单就只剩自启/退出。
        if !snap.recent.isEmpty {
            let header = NSMenuItem(title: "最近复制（点一条即上屏）", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            for entry in snap.recent {
                let item = NSMenuItem(
                    title: entry.menuTitle(), action: #selector(pasteHistoryEntry(_:)), keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.text
                menu.addItem(item)
            }

            menu.addItem(.separator())
        }

        // 清空缓冲：**暂时不摆**。动作本身还在，
        // 要恢复就把下面几行放回来 —— `clearBuffer` 一直留着。
        // let clear = NSMenuItem(title: "清空缓冲", action: #selector(clearBuffer), keyEquivalent: "")
        // clear.target = self
        // clear.isEnabled = snap.latestLength != nil
        // menu.addItem(clear)

        // 开机自启。**把前置条件写在标题里**——宁可这里说清楚，
        // 也不要让用户点了一下、自启起来一个读不到任何选区的瞎进程。
        // 自启目标（build/MidPaste.app / 当前 bundle）不摆：它只对排障有用，日志里都有。
        let login = NSMenuItem(
            title: LoginItem.blocker().map { "开机自启（\($0)）" } ?? "开机自启",
            action: #selector(toggleLoginItem), keyEquivalent: ""
        )
        login.target = self
        login.state = LoginItem.isEnabled ? .on : .off
        login.isEnabled = LoginItem.blocker() == nil
        menu.addItem(login)

        menu.addItem(.separator())
        addCheckForUpdatesItem(to: menu)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    /// 和 chord 同一个入口名：自动检查由 Sparkle 按 Info.plist 在后台做，
    /// 这里给用户一个「现在就看」的入口。没辅助功能权限时也保留 —— 检查更新不需要它。
    private func addCheckForUpdatesItem(to menu: NSMenu) {
        let item = NSMenuItem(
            title: "检查更新…",
            action: #selector(checkForUpdates), keyEquivalent: ""
        )
        item.target = self
        menu.addItem(item)
    }

    @objc private func checkForUpdates() {
        Log.shared.log("菜单栏：手动检查更新")
        updaterController.updater.checkForUpdates()
    }

    @objc private func clearBuffer() {
        engine.clearBuffer()
        refresh()
        Log.shared.log("菜单栏：已清空缓冲")
    }

    @objc private func pasteHistoryEntry(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        engine.pasteHistory(text)
    }

    @objc private func openAccessibilitySettings() {
        // 流程与 chord / TextSync 一致，见 `PermissionGuide`：先解释（一个弹窗），
        // 然后打开设置并在访达里选中「该拖进去的那一份」。
        guard PermissionGuide.confirm(
            appName: "MidPaste",
            reason: "它要读出你选中的文字、并替你在光标处上屏，必须先被允许「控制这台电脑」。"
        ) else { return }

        // 这个菜单项要做两件事，缺任何一件它就不成立：
        //
        // 1. 打开面板（`PermissionGuide` 的弹窗已经解释了「为什么要开、要做什么」）。
        // 2. **在 Finder 里选中要授权的那一份**，用户直接拖进列表即可 —— 这是最不容易
        //    出错的一步：路径不用手抄，也不会拖错对象（见 `PermissionGuide.identity`）。
        //
        // 有意**不**调 `AXAccess.promptForTrust()`：那会在我们的弹窗之后再弹一个系统
        // 「…想要控制这台电脑」。登记不靠它——把 .app 拖进
        // 列表，系统当场登记。想加回系统引导就调它，代价是多一个弹窗。
        PermissionGuide.openSettings()
        PermissionGuide.reveal()
    }

    @objc private func toggleLoginItem() {
        if LoginItem.isEnabled {
            LoginItem.disable()
            Log.shared.log("菜单栏：已关闭开机自启")
        } else {
            do {
                try LoginItem.enable()
                Log.shared.log("菜单栏：已开启开机自启 → \(LoginItem.targetDescription)")
                Log.shared.log("  ⚠️ 首次需要给 \(LoginItem.targetDescription) 授一次辅助功能权限，"
                    + "否则自启起来的实例读不到选区")
            } catch {
                Log.shared.log("菜单栏：开启开机自启失败 —— \(error)")
            }
        }
        refresh()
    }

    @objc private func quit() {
        Log.shared.log("菜单栏：退出")
        exit(0)
    }
}
