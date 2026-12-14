import Foundation

/// 「四指轻点」的判定参数。
///
/// 默认值全部来自**真机实测**（macOS 27.2 / 内建触控板 / 2026-09-24），
/// 每组动作各取 3–5 段样本：
///
/// | 动作 | 手指数 | 时长（秒） | magnify 事件数 |
/// |---|---|---|---|
/// | **四指轻点** | 4 | 0.136–0.166 | **1** |
/// | 四指轻扫 | 4 | 0.227–0.301 | 7–10 |
/// | 四指捏合 | 4 | 0.256–0.331 | 9–10 |
/// | 三指拖移 | 3 | 0.471–0.496 | 0 |
///
/// 两条阈值都留了整段余量：时长 0.20 落在 0.166 与 0.227 之间；
/// magnify 2 落在 1 与 7 之间。
///
/// **magnify 那条比时长更值钱**：它是系统对「手指正在收拢/滑动」的判读，
/// 跟你手快手慢无关——停着不动的轻点只会产生起始那一下。时长单独用会撞
/// （"慢一点的轻点" vs "快一点的轻扫"），所以判定是三条与运算。
public struct FourFingerTapPolicy: Equatable {
    /// 必须正好这么多指（实测里三指拖移是干净的 3 指，所以这一条就能把它们分开）。
    public var fingers: Int
    /// 接触时长上限（秒）。
    public var maxDuration: Double
    /// 允许落在这一段接触里的 magnify 事件数上限。
    public var maxMagnifyEvents: Int
    /// 至少这么多帧才算数——单帧毛刺（掌压、手指擦过）不该触发粘贴。
    public var minFrames: Int

    public init(
        fingers: Int = 4,
        maxDuration: Double = 0.20,
        maxMagnifyEvents: Int = 2,
        minFrames: Int = 4
    ) {
        self.fingers = fingers
        self.maxDuration = maxDuration
        self.maxMagnifyEvents = maxMagnifyEvents
        self.minFrames = minFrames
    }
}

/// 从「触点帧 + 手势事件」里识别四指轻点。
///
/// ## 为什么放在 Core
///
/// 触控板那一半（读私有框架）不可测，而**判定**这一半是唯一需要动脑的地方：
/// 阈值、边界、误判方向。把它做成纯逻辑，就能拿实测样本在无权限、无 GUI 的
/// 环境里跑单测——包括「一次四指轻扫不许被判成轻点」这种回归。
///
/// ## 误判方向是有意的
///
/// 所有边界都偏向「不触发」：手指数必须**正好**是 4（掌压到 5 指、掉到 3 指都不算）、
/// 帧数不够不算、超时不算。漏判的代价是「这次没粘贴，我再点一次」；
/// 误判的代价是「我本来要切空间，结果往某个 app 里贴了一段字」——后者糟得多。
/// 和这个项目一贯的立场一致：读不到就老实读不到。
public struct FourFingerTapRecognizer {
    /// 一段接触的实测特征。**不管判定结果如何都返回**——调用方据此打日志，
    /// 让阈值能按真机手感校准，而不是靠猜。
    public struct Episode: Equatable {
        public let maxFingers: Int
        public let duration: Double
        public let frames: Int
        public let magnifyEvents: Int
        public let isTap: Bool
    }

    /// magnify 事件与接触窗口的对齐宽容（秒）。
    ///
    /// 实测里两者不是同一帧到的：轻点的 magnify 常常比第一帧触点早一两帧。
    static let magnifyWindowSlack: Double = 0.05

    public let policy: FourFingerTapPolicy

    private var open: (maxFingers: Int, startedAt: Double, frames: Int, lastFrameAt: Double)?
    private var magnifyTimes: [Double] = []

    public init(policy: FourFingerTapPolicy = FourFingerTapPolicy()) {
        self.policy = policy
    }

    /// 喂一个手势事件（系统判读出「手指在收拢/滑动」时才会来）。
    public mutating func magnify(at time: Double) {
        magnifyTimes.append(time)
        // 判定窗口最长也就 maxDuration，留 2 秒足够；不留会一直涨。
        if let cutoff = magnifyTimes.last.map({ $0 - 2.0 }) {
            magnifyTimes.removeAll { $0 < cutoff }
        }
    }

    /// 喂一帧触点。`fingers == 0` 表示这段接触结束——此时返回它的特征与判定；
    /// 其余情况返回 nil（还没结束，或者根本没有接触段）。
    public mutating func touch(at time: Double, fingers: Int) -> Episode? {
        if fingers > 0 {
            if var current = open {
                current.maxFingers = max(current.maxFingers, fingers)
                current.frames += 1
                current.lastFrameAt = time
                open = current
            } else {
                open = (fingers, time, 1, time)
            }
            return nil
        }
        guard let ended = open else { return nil }
        open = nil
        return judge(maxFingers: ended.maxFingers, startedAt: ended.startedAt,
                     endedAt: time, frames: ended.frames)
    }

    /// 兜底：结尾那一帧可能不来（框架只在有手指时投递，收尾帧实测偶尔丢）。
    ///
    /// **不兜的话会静默失效**：接触段永远不关闭，之后每一次四指轻点都被算进同一段，
    /// 时长越积越长 → 从此再也不触发，而且没有任何迹象。所以由看门狗调用它，
    /// 把挂住的段按「最后一帧的时间」当作结束。
    public mutating func flushIfStale(now: Double, staleAfter: Double = 1.0) -> Episode? {
        guard let ended = open, now - ended.lastFrameAt > staleAfter else { return nil }
        open = nil
        return judge(maxFingers: ended.maxFingers, startedAt: ended.startedAt,
                     endedAt: ended.lastFrameAt, frames: ended.frames)
    }

    private func judge(maxFingers: Int, startedAt: Double, endedAt: Double, frames: Int) -> Episode {
        let duration = endedAt - startedAt
        let window = (startedAt - Self.magnifyWindowSlack)...(endedAt + Self.magnifyWindowSlack)
        let magnify = magnifyTimes.filter { window.contains($0) }.count
        let isTap = maxFingers == policy.fingers
            && duration <= policy.maxDuration
            && magnify <= policy.maxMagnifyEvents
            && frames >= policy.minFrames
        return Episode(
            maxFingers: maxFingers,
            duration: duration,
            frames: frames,
            magnifyEvents: magnify,
            isTap: isTap
        )
    }
}
