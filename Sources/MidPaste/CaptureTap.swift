import CoreGraphics
import Foundation
import MidPasteCore

/// 产品的 CGEventTap：**一个 tap 同时服务两个目的**。
///
/// - `leftMouseUp` → 触发一次捕获（顺带把「光标 role / 焦点可编辑」缓存刷新）
/// - `otherMouseDown`(button 2) → 决定这次中键是**吞掉**（我们要拿它粘贴）
///   还是原样放行
///
/// 这是相对同类工具的一处收敛：常见的做法是用 `MouseMonitor` + 中键 tap +
/// 选区 monitor + 触控板 monitor 四个组件，而这里左键和中键本来就需要同一份
/// 「光标下是什么」的信息，合成一个 tap 就够。
///
/// 与 M0 探针的 `ProbeTap` 的关键差别：**`.defaultTap`**。探针是 `ListenOnly`
/// ——它绝不能吞事件；产品必须能吞，否则中键贴在浏览器里会**既开新标签又粘贴**。
final class CaptureTap {
    /// 一次「左键抬起」所代表的选区手势。
    ///
    /// 存在的理由很实际：日志实测显示**几乎每次鼠标抬起都会触发一次捕获尝试**
    /// （点一下把光标放进输入框也算，那时候根本没有选区）。而 ⌘C 兜底比 AX 查询
    /// 贵得多——它会动用户的剪贴板。所以兜底只在这个手势**可能真的选中了东西**
    /// 时才跑：拖拽过，或双击/三击。
    ///
    /// 注意这道闸门**与 app 无关**——它不是白名单，对谁都一样。
    struct SelectionGesture {
        /// 从按下到抬起之间，鼠标离按下点最远移动了多少像素。
        ///
        /// **不能用「有没有产生过 leftMouseDragged」当判据**——那是踩过的坑：
        /// 微信里长按消息（它自己的选中手势）时，手抖一两个像素就会产生拖拽事件，
        /// 于是长按被当成划选、去合成 ⌘C，把长按弹出的菜单里的「复制」触发了、
        /// 菜单被关掉，用户就选不中消息。
        /// 实测同一段日志里：真划选的按住只有 0.08–0.16s，而长按是 0.60–0.76s。
        var dragDistance: CGFloat
        /// 移动距离是否够得上「一次划选」。
        var didDrag: Bool
        /// 系统给的连击计数：1 = 单击，2 = 双击，3 = 三击。
        var clickState: Int
        /// 按下之后**停了多久才开始移动**（秒）。没移动过则为 nil。
        ///
        /// 这是区分两种手势的关键信号：正常划选是「按下即动」，而「长按进入某个模式
        /// 再拖」（微信多选消息就是这个形状）会在按下后先停一会儿。
        /// 先记下来——上一轮我靠猜（先猜缓存、再猜手抖）连错两次，这次先量。
        var timeToFirstDrag: TimeInterval?
        /// 按住时长（秒）。长按和划选是两种不同的手势，而系统给的 clickState
        /// 可能一模一样（实测微信长按报 clickState=0）——所以要看按住时长 + 移动距离。
        var heldSeconds: TimeInterval

        /// 这个手势有没有可能产生选区。判定本身在 Core 里，有单测——
        /// 它决定的是「要不要动用户的剪贴板」，不该埋在视图层的条件里。
        var couldHaveSelected: Bool {
            ClipboardFallbackPolicy.allowsFallback(
                didDrag: didDrag, clickState: clickState, heldSeconds: heldSeconds
            )
        }
    }

    /// 返回 true = 吞掉这次中键（我们接管了它）。**必须在回调里同步给出**：
    /// 吞不吞是事件层的决定，没办法延后。所以这里只查内存缓存，绝不发 AK 查询。
    var onMiddleDown: ((CGPoint) -> Bool)?
    var onLeftMouseDown: ((CGPoint) -> Void)?
    var onLeftMouseUp: ((CGPoint, SelectionGesture) -> Void)?
    /// 指针移动（**已按 `pointerRefreshInterval` 节流**）。用来让「光标下方是什么」
    /// 这个缓存跟上鼠标位置——见 `pointerRefreshInterval` 的说明。
    var onPointerMoved: ((CGPoint) -> Void)?

    /// AppKit 的手势事件（`NSEventTypeGesture` = 29、`Magnify` = 30）。
    ///
    /// 为什么盯这两个数：多指一接触触控板，系统就会持续发这类事件（实测：四指轻点
    /// 0.15 秒里来 10–12 个）。四指轻点的识别需要它——判据里最值钱的一条就是
    /// 「这一段接触里来了几个 magnify」，而那个数只有这里拿得到。
    /// 用 rawValue 是因为 `CGEventType` 没有对应的 Swift case。
    static let gestureEventRawValues: Set<UInt32> = [29, 30]

    /// `NSEventTypeMagnify` —— 系统在判读出「手指正在收拢/滑动」时发的那个。
    /// 四指轻点与轻扫/捏合的分界主要靠它（见 `FourFingerTapPolicy`）。
    static let magnifyEventRawValue: UInt32 = 30

    /// 手势事件。**回调里只判类型就往回放**——不读任何字段、不吞事件
    /// （四指轻扫该弹调度中心还是弹），也不做任何可能阻塞的事。
    var onGestureEvent: ((CGEventType) -> Void)?

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var swallowNextUp = false
    private var leftMouseDownPoint: CGPoint?
    private var maxDragDistance: CGFloat = 0
    private var leftMouseDownAt: CFAbsoluteTime = 0
    private var firstDragAt: CFAbsoluteTime = 0
    private var lastPointerRefresh: CFAbsoluteTime = 0

    /// 指针移动时刷新门禁事实的最小间隔。
    ///
    /// 为什么要靠移动事件刷新：中键的判定必须**同步**给出（吞不吞是事件层的决定），
    /// 而「光标下方是什么」**随位置变**。只在左键时刷新的话，用户选完字、把鼠标移到
    /// 书签栏再按中键，用到的就是早已过期的角色——实测日志里正是
    /// `光标role=AXGroup 焦点可写=是（缓存已过期）`，于是书签上的中键被当成粘贴。
    ///
    /// 为什么不在回调里同步查：那条 AX 调用的最坏耗时由 messagingTimeout 决定，
    /// 目标 app 一忙就能把 tap 回调拖到被系统停掉。所以回调里**只做时间戳判断**，
    /// 真正的查询照旧丢给工作队列（链查询实测每次约 0.5ms，80ms 一次可以忽略）。
    /// 取 0.05s：链查询实测每次约 0.5ms，50ms 一次约 1% 单核；而人选好位置到按下之间
    /// 通常会停一下（>100ms），所以按下时缓存里基本就是**光标当前所在**的那条链。
    /// 太松（比如 200ms）会在「快速移到书签栏立刻按中键」时用到过期角色——
    /// 那正是用户报的那个 bug。
    static let pointerRefreshInterval: TimeInterval = 0.05

    static let eventsOfInterest: [CGEventType] = [
        .leftMouseDown, .leftMouseDragged, .leftMouseUp,
        .otherMouseDown, .otherMouseUp,
        .mouseMoved,
    ]

    static var mask: CGEventMask {
        var mask = eventsOfInterest.reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) }
        for raw in gestureEventRawValues { mask |= CGEventMask(1) << raw }
        return mask
    }

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<CaptureTap>.fromOpaque(refcon).takeUnretainedValue()
                return me.handle(type: type, event: event)
            },
            userInfo: refcon
        )

        guard let tap else { return false }
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    /// tap **会静默死亡**：超时被停、睡眠唤醒后失效。而且 `tapDisabledByTimeout`
    /// 只在 tap 还在投递事件时才会到达——所以光靠那个回调救不回来，必须定期探活。
    var isDead: Bool {
        guard let tap else { return true }
        return !CGEvent.tapIsEnabled(tap: tap)
    }

    /// 彻底重建。只 `tapEnable` 未必救得回睡眠唤醒后的失效 tap。
    func restart() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        start()
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        tap = nil
        runLoopSource = nil
    }

    /// 回调运行在主 run loop 上。**里面绝不做 AX 查询或任何可能阻塞的事**——
    /// 回调超时会让系统直接停掉 tap。
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            Log.shared.log("tap 被系统停用 (\(type.rawValue))，正在重新启用")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        // 手势事件放在读鼠标字段**之前**：它们没有鼠标按键号，也不该走到下面那套
        // 左右中键的状态机里。只报个类型、原样放行。
        if Self.gestureEventRawValues.contains(type.rawValue) {
            onGestureEvent?(type)
            return Unmanaged.passUnretained(event)
        }

        let button = event.getIntegerValueField(.mouseEventButtonNumber)

        switch type {
        case .leftMouseDown:
            leftMouseDownPoint = event.location
            maxDragDistance = 0
            firstDragAt = 0
            leftMouseDownAt = CFAbsoluteTimeGetCurrent()
            onLeftMouseDown?(event.location)
            return Unmanaged.passUnretained(event)

        case .mouseMoved:
            // 高频事件，所以这里只做一次时间戳比较——AX 查询绝不放进这个回调
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastPointerRefresh >= Self.pointerRefreshInterval {
                lastPointerRefresh = now
                onPointerMoved?(event.location)
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseDragged:
            // 拖拽期间这个回调非常频繁，所以只做一次距离比较
            if let origin = leftMouseDownPoint {
                let dx = event.location.x - origin.x
                let dy = event.location.y - origin.y
                let distance = (dx * dx + dy * dy).squareRoot()
                maxDragDistance = max(maxDragDistance, distance)
                // 第一次达到「算得上移动」的距离时记一笔
                if firstDragAt == 0, ClipboardFallbackPolicy.isDrag(distancePoints: Double(distance)) {
                    firstDragAt = CFAbsoluteTimeGetCurrent()
                }
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseUp:
            let distance = maxDragDistance
            let gesture = SelectionGesture(
                dragDistance: distance,
                didDrag: ClipboardFallbackPolicy.isDrag(distancePoints: Double(distance)),
                clickState: Int(event.getIntegerValueField(.mouseEventClickState)),
                timeToFirstDrag: firstDragAt == 0 ? nil : firstDragAt - leftMouseDownAt,
                heldSeconds: leftMouseDownAt == 0 ? 0 : CFAbsoluteTimeGetCurrent() - leftMouseDownAt
            )
            leftMouseDownPoint = nil
            maxDragDistance = 0
            onLeftMouseUp?(event.location, gesture)
            return Unmanaged.passUnretained(event)

        case .otherMouseDown:
            // 只认中键（button 2）。侧键也走 otherMouse*，不区分的话
            // 按一下侧键就会粘贴——macpaste 就是这个毛病。
            // 顺手记下按键号：合成事件如果没带上正确的 buttonNumber，
            // 就会在这里被静默忽略，是「中键没反应」的高发原因。
            Log.shared.debug("otherMouseDown button=\(button)\(button == 2 ? "" : "（不是中键，放行）")")
            guard button == 2 else { return Unmanaged.passUnretained(event) }
            swallowNextUp = onMiddleDown?(event.location) ?? false
            return swallowNextUp ? nil : Unmanaged.passUnretained(event)

        case .otherMouseUp where button == 2 && swallowNextUp:
            swallowNextUp = false
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }
}
