import CoreGraphics
import Foundation

/// 一个带锁的盒子。
///
/// 需要的理由很具体：`Engine` 的状态被**两个队列**碰——事件 tap 回调在主
/// run loop 上（必须同步、不能阻塞），AX 查询和上屏在专用串行队列上。
/// 与其到处传队列，不如把共享状态收进一个锁里，读写的边界一眼可见。
final class Locked<Value> {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    func with<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    func read<R>(_ body: (Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(value)
    }
}
