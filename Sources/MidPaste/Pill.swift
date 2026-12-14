import AppKit
import Foundation

/// 鼠标旁边的瞬时反馈（M2 的 pill）。
///
/// ## 两条硬约束
///
/// 违反任何一条，后果都比「没有反馈」更糟：
///
/// 1. **绝不能抢焦点。** 一旦这个面板成了焦点元素，`kAXFocusedUIElement` 返回的就是
///    它自己——**粘贴目标当场变成我们自己的面板**，中键会往面板里贴字。
///    所以要 `NSPanel` + `.nonactivatingPanel`，再把 `canBecomeKey/Main` 硬覆写成
///    false（见 `PillPanel`）。
///
/// 2. **绝不能挡住点击。** 它出现在鼠标旁边，也就是用户**刚点完的地方**；
///    不设 `ignoresMouseEvents` 就会吃掉下一次点击，而且症状极其莫名其妙。
///
/// ## 为什么只在成功时显示
///
/// 实测日志显示：**几乎每次鼠标抬起都会触发一次捕获尝试**，而其中绝大多数是
/// 「空选区/读不到」（点一下把光标放进输入框、点一下取消选中）。所以失败态
/// **绝不能**弹东西，否则每次点击都闪一下，很快就变成噪声。
///
/// 只有真的捕获到内容、或真的贴上去了，才值得说一句。
final class Pill {
    enum State {
        /// 捕获成功——第二缓冲区里现在有东西了。
        case copied
        /// 上屏成功。
        case pasted

        /// **用常规的复制／粘贴图标。**
        ///
        /// 一开始我选了「两个方块 / 下箭头」，理由是「没文字了，两种状态要靠形状拉开
        /// 差距」。这个理由错了，错在**优化了错的标准**：
        ///
        /// **这两种状态在时间上是分开出现的**——选完字看到「已复制」，按完中键才看到
        /// 「已粘贴」，几乎不会并排出现。所以「互相分得开」远不如「一眼认得出这是哪个
        /// 动作」重要。而常规图标是所有人从别的软件里已经学会的；下箭头会被读成
        /// **下载**，那是更糟的误导。
        ///
        /// 另外当时说「两个都是纸上叠纸、小尺寸分不清」也是**想出来的，没看**。
        /// 渲染出来比过之后：小尺寸下确实不如方块/箭头差异大，但真实条件是 Retina
        /// （30pt 圆盘 = 60px），两者都清楚。
        var symbolName: String {
            switch self {
            case .copied: return "doc.on.doc"
            case .pasted: return "doc.on.clipboard"
            }
        }

        /// 给 VoiceOver 的。画面上不显示文字，但不能对辅助技术也沉默。
        var accessibilityLabel: String {
            switch self {
            case .copied: return "已复制到第二缓冲区"
            case .pasted: return "已粘贴"
            }
        }
    }

    /// 面板绝不能成为 key/main 窗口——见类型注释里的第 1 条。
    private final class PillPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private var panel: PillPanel?
    private var hideWork: DispatchWorkItem?
    private let duration: TimeInterval

    init(duration: TimeInterval = 2.0) {
        self.duration = duration
    }

    /// 在鼠标旁边显示。**必须在主线程调用**。
    ///
    /// `at` 为 nil 时用当前鼠标位置——捕获和粘贴都发生在鼠标处，所以这就是对的位置。
    @discardableResult
    func show(_ state: State, at point: CGPoint? = nil) -> NSRect {
        dispatchPrecondition(condition: .onQueue(.main))

        let anchor = point ?? NSEvent.mouseLocation
        let view = PillView(state: state)
        let size = view.fittingSize

        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.contentView = view

        // 放在光标的右下方：既贴着鼠标，又不会正好压在指针底下
        var origin = CGPoint(x: anchor.x + 16, y: anchor.y - size.height - 16)
        // 别跑出屏幕（多显示器下逐屏找）
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - size.width - 4)
            origin.y = min(max(origin.y, visible.minY + 4), visible.maxY - size.height - 4)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)

        // 重新显示时取消上一次的隐藏，避免连点时闪一下就没了
        hideWork?.cancel()
        panel.alphaValue = 0
        panel.orderFrontRegardless()   // 不激活 app 也让它出现
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }

        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
        return panel.frame
    }

    private func hide() {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0
        } completionHandler: {
            panel.orderOut(nil)
        }
    }

    private func makePanel() -> PillPanel {
        let panel = PillPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        // 高于普通窗口（否则会被全屏 app 盖住），但不抢菜单栏/通知的位置
        panel.level = .statusBar
        panel.ignoresMouseEvents = true          // ← 硬约束 2
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        // 在所有 Space / 全屏 app 上都能出现，且不参与 Cmd-Tab 循环
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }
}

/// pill 的外观：一颗深色半透明圆角胶囊 + 图标 + 文字。
private final class PillView: NSView {
    private let state: Pill.State
    private let icon: NSImage?

    init(state: Pill.State) {
        self.state = state
        self.icon = NSImage(
            systemSymbolName: state.symbolName,
            accessibilityDescription: state.accessibilityLabel
        )
        super.init(frame: .zero)
        setAccessibilityLabel(state.accessibilityLabel)
    }

    required init?(coder: NSCoder) { fatalError("不支持 nib") }

    /// 圆盘直径。30pt 在 Retina 上够放一个清晰的 15pt 符号，又不显得笨重。
    private let side: CGFloat = 30
    private let iconSide: CGFloat = 17

    override var fittingSize: NSSize { NSSize(width: side, height: side) }

    override func draw(_ dirtyRect: NSRect) {
        // 深色底的圆盘。这一层是**可读性的必要条件**，不是装饰：
        // 图标是白的，压在白色文档、浅色网页上会直接看不见——反馈会在最不该
        // 失效的地方静默消失。（不用 NSVisualEffectView 模糊材质：一个闪现两秒的
        // 东西不值得那个开销，而且模糊在纯色背景上看不出差别。）
        NSColor(white: 0.09, alpha: 0.86).setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5)).fill()

        guard let icon else { return }
        // 染成白色：这是自绘窗口，不像菜单栏那样有系统的 template 机制代劳
        let tinted = NSImage(size: NSSize(width: iconSide, height: iconSide), flipped: false) { rect in
            icon.draw(in: rect)
            NSColor.white.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        let inset = (side - iconSide) / 2
        tinted.draw(
            in: NSRect(x: inset, y: inset, width: iconSide, height: iconSide),
            from: .zero, operation: .sourceOver, fraction: 1
        )
    }
}
