import Darwin
import Foundation

/// 读触控板的原始触点——**只取「手指数 + 时刻」**。
///
/// ## 为什么需要它，以及为什么是全仓唯一碰私有框架的地方
///
/// macOS **不把「四指轻点」当成一个事件发出来**：多指手势在触控板驱动/系统手势层
/// 就被消费掉了（三指轻点=查词、四指轻扫=调度中心…）。所以想识别一个系统没有的手势，
/// 只能自己去读触点。`MultitouchSupport.framework` 给的正是每帧的触点数据。
///
/// 代价是**私有**：随系统更新可能静默失效。而「静默失效」是这个项目最忌讳的失败模式。
/// 因此这里遵守两条规则。
///
/// 1. **拿不到就明说。** 框架打不开、符号缺失、设备枚举不到 → `availability` 说明原因；
///    更阴的一种是「能启动但一帧数据都没有」——那由 `crossCheck()` 用**事件 tap 的
///    手势事件**当旁证抓出来（见那里）。绝不装作在工作。
/// 2. **只取手指数与时刻。** 触点数据里还有每根手指的坐标，我们**一个都不读**——
///    「缓冲区只在内存、不留痕」这条立场不为它破例。
/// 3. **不吞事件。** 这里是旁听，不改变系统手势行为：四指轻扫该弹调度中心还是弹。
///
/// 实测（macOS 27.2 / 内建触控板 / 2026-09-24）：框架可加载、枚举到 2 个设备、
/// `MTDeviceStart` 返回 0、有手指时约 67 帧/秒。
final class MultitouchReader {
    enum Availability: Equatable {
        case ok
        /// 起来了，但一帧触点都没收到——比「不可用」更阴，所以单独一态。
        case noFrames
        case unavailable(String)

        var isUsable: Bool { self == .ok }

        var description: String {
            switch self {
            case .ok: return "✅ 可用"
            case .noFrames: return "⚠️ 收不到触点帧"
            case .unavailable(let why): return "❌ 不可用（\(why)）"
            }
        }
    }

    static let frameworkPath =
        "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"

    private typealias CreateList = @convention(c) () -> Unmanaged<CFMutableArray>?
    private typealias Callback =
        @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias Register = @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
    private typealias StartStop = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32

    /// C 回调带不了上下文，所以数据经由静态槽转出去。用产品层现成的 `Locked` 而不是
    /// 再造一个锁——回调来自框架自己的线程，主线程同时会读计数。
    private struct Stats {
        var frames = 0
        var gestureEvents = 0
        var sink: ((Int) -> Void)?
        var loggedFirstFrame = false
    }
    private static let stats = Locked(Stats())

    /// 事件 tap 看到的手势事件数。它和触点帧是**两条独立的数据通路**，
    /// 正好可以互相印证：有手指在触控板上就必然有手势事件，所以
    /// 「手势事件很多、触点帧为零」只能说明触点那条路坏了。
    func noteGestureEvent() {
        Self.stats.with { $0.gestureEvents += 1 }
    }

    private static let contactCallback: Callback = { _, _, fingers, _, _ in
        // 只取手指数。**不用框架给的时间戳**——判定要把触点帧和事件 tap 收到的手势事件
        // 对齐到同一条时间轴上，而那个时间戳的时钟没法保证一致；所以两端都在**收到的
        // 那一刻**用 `CACurrentMediaTime()` 打时间，实测（2026-09-24）对齐正常。
        // 触点里的坐标同样一律不读（见类型注释第 2 条）。
        let sink = MultitouchReader.stats.with { s -> ((Int) -> Void)? in
            s.frames += 1
            return s.sink
        }
        sink?(Int(fingers))
        return 0
    }

    private var handle: UnsafeMutableRawPointer?
    private var devices: [UnsafeMutableRawPointer] = []
    private var registerFn: Register?
    private var startFn: StartStop?
    private var stopFn: StartStop?
    private(set) var availability: Availability

    /// 只做静态检查（加载 + 符号 + 枚举设备），**不启动设备**——给 `doctor` 用。
    static func probe() -> Availability {
        guard let handle = dlopen(frameworkPath, RTLD_NOW) else {
            return .unavailable("框架打不开")
        }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "MTDeviceCreateList") else {
            return .unavailable("缺少 MTDeviceCreateList")
        }
        let create = unsafeBitCast(symbol, to: CreateList.self)
        for name in ["MTRegisterContactFrameCallback", "MTDeviceStart"] where dlsym(handle, name) == nil {
            return .unavailable("缺少 \(name)")
        }
        guard let list = create()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else {
            return .unavailable("枚举不到触控板设备")
        }
        return .ok
    }

    /// `sink` 会在**框架自己的线程**上被调用，调用方负责切回主线程。
    init(sink: @escaping (Int) -> Void) {
        Self.stats.with { $0.sink = sink }

        guard let handle = dlopen(Self.frameworkPath, RTLD_NOW) else {
            self.handle = nil
            availability = .unavailable("框架打不开")
            return
        }
        self.handle = handle

        func symbol<T>(_ name: String, _ type: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }
        let create = symbol("MTDeviceCreateList", CreateList.self)
        registerFn = symbol("MTRegisterContactFrameCallback", Register.self)
        startFn = symbol("MTDeviceStart", StartStop.self)
        stopFn = symbol("MTDeviceStop", StartStop.self)

        guard let create, registerFn != nil, startFn != nil else {
            availability = .unavailable("符号缺失（系统版本变了？）")
            return
        }
        guard let list = create()?.takeRetainedValue() else {
            availability = .unavailable("枚举不到触控板设备")
            return
        }
        for i in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let device = UnsafeMutableRawPointer(mutating: raw)
            registerFn?(device, Self.contactCallback)
            _ = startFn?(device, 0)
            devices.append(device)
        }
        availability = devices.isEmpty ? .unavailable("没有触控板设备") : .ok
    }

    deinit { stop() }

    func stop() {
        for device in devices { _ = stopFn?(device, 0) }
        devices.removeAll()
    }

    var framesReceived: Int { Self.stats.read { $0.frames } }

    /// 交叉验证触点通路是否真的在给数据。
    ///
    /// **为什么不用「启动 3 秒还没帧就报警」**：没人碰触控板的时候当然没有帧，
    /// 那会把正常的静默误报成故障。手势事件只会在**有手指接触**时才来，所以用它当
    /// 旁证：攒够一批手势事件却仍然零触点帧，才是真的坏了——这条判据不会有误报。
    ///
    /// 返回 true = 这次调用发现了通路故障（只报一次）。
    @discardableResult
    func crossCheck() -> Bool {
        guard availability == .ok else { return false }
        let snapshot = Self.stats.read { ($0.gestureEvents, $0.frames) }
        guard snapshot.0 >= 20, snapshot.1 == 0 else { return false }
        availability = .noFrames
        Log.shared.log("""
        四指手势：⚠️ 事件流里有 \(snapshot.0) 个手势事件（说明手指确实在触控板上），\
        但私有框架一帧触点都没给 —— 这条通路暂时失效，四指轻点按停用处理；\
        触点帧恢复后会自动拨回。
        """)
        return true
    }

    /// 首帧到达时记一条——这是「数据真的在流」的唯一正向证据。
    func logFirstFrameIfNeeded() {
        let shouldLog = Self.stats.with { s -> Bool in
            guard s.frames > 0, !s.loggedFirstFrame else { return false }
            s.loggedFirstFrame = true
            return true
        }
        if shouldLog { Log.shared.log("四指手势：已收到第一帧触点，识别器在工作") }
    }

    /// 给日志看的一行状态。
    var statusDescription: String {
        switch availability {
        case .ok: return "✅ 可用（已收 \(framesReceived) 帧触点）"
        case .noFrames: return "⚠️ 收不到触点帧，已停用"
        case .unavailable(let why): return "❌ 不可用（\(why)）"
        }
    }

    /// 触点帧恢复后把状态拨回可用。
    ///
    /// `crossCheck` 会在「手势事件很多、帧为零」时判失效，但睡眠唤醒这类短暂断流
    /// 之后帧会自己回来。状态卡在 `.noFrames` 不拨回的话，日志会一直说「已停用」，
    /// 而四指其实早就正常了。
    func recoverIfFramesArrived() {
        guard availability == .noFrames, framesReceived > 0 else { return }
        availability = .ok
        Log.shared.log("四指手势：触点帧恢复，四指轻点重新可用")
    }
}
