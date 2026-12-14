import CoreGraphics
import Foundation

/// M0 用的 CGEventTap。
///
/// 与产品版（M1）的两处刻意差异：
///
/// - **`.listenOnly`**：探针绝不吞事件。产品版会用 `.defaultTap` 并按次决定
///   吞不吞（否则在浏览器里中键既开新标签又粘贴）。
/// - **`.tailAppendEventTap`**：挂在队尾，把对系统的影响降到最低。
///
/// tap 会**静默死亡**——超时被系统停掉、睡眠唤醒后失效。所以既要处理
/// `tapDisabledByTimeout`，也要能整个重建（只重新 enable 未必救得回来，
/// 实测结论是「重建才是唯一可靠的复活方式」）。
final class ProbeTap {
    /// 回调在**主 run loop** 上跑。里面**绝不能做 AX 查询或任何可能阻塞的事**：
    /// 回调超时 → 系统停掉 tap → 探针静默失效。
    var onEvent: ((CGEventType, CGEvent) -> Void)?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    static let eventsOfInterest: [CGEventType] = [
        .leftMouseDown, .leftMouseDragged, .leftMouseUp,
        .otherMouseDown, .otherMouseUp,
        .keyDown,
    ]

    static var mask: CGEventMask {
        eventsOfInterest.reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) }
    }

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: Self.mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<ProbeTap>.fromOpaque(refcon).takeUnretainedValue()
                me.deliver(type: type, event: event)
                // listenOnly：原样放行，我们从不修改
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        )

        guard let tap else { return false }
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func deliver(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            FileHandle.standardError.write(
                Data("[probe] tap 被系统停用 (\(type.rawValue))，重新启用\n".utf8)
            )
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        onEvent?(type, event)
    }

    /// tap 还活着吗？被系统停掉时 `isEnabled` 会变 false。
    var isDead: Bool {
        guard let tap else { return true }
        return !CGEvent.tapIsEnabled(tap: tap)
    }

    /// 彻底重建。只 `tapEnable` 未必能唤醒睡眠唤醒后失效的 tap。
    func restart() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
        start()
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    // MARK: - 事件判读

    /// ⇧+方向键 或 ⌘A —— 「键盘产生的选区」。
    ///
    /// 只看修饰键和按键编号，**从不记录用户敲了什么**。
    static func isSelectionExtending(flags: CGEventFlags, keyCode: Int64) -> Bool {
        let arrows: Set<Int64> = [123, 124, 125, 126]   // ← → ↓ ↑
        if flags.contains(.maskShift), arrows.contains(keyCode) { return true }
        if flags.contains(.maskCommand), keyCode == 0 { return true }   // ⌘A
        return false
    }
}
