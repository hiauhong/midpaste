import AppKit
import CoreGraphics
import Foundation
import MidPasteAX
import MidPasteCore

/// 编排层。M1 的全部逻辑就三件事：**捕获 → 存缓冲 → 中键上屏**。
///
/// 并发纪律（三条，违反任何一条都会产生静默失效）：
///
/// 1. **tap 回调（主 run loop）里只碰内存**：它必须同步返回「吞不吞」，
///    所以绝不发 AX 查询。要用的 AX 事实提前缓存在 `state` 里。
/// 2. **AX 查询与上屏都在 `work` 这一个串行队列上**：既不阻塞主 run loop，
///    也天然把「读选中」和「写回去」串起来，不会互相插队。
/// 3. **门禁时间线（`CaptureGate`）只在主队列上碰**——它记录的是鼠标事件序。
final class Engine {
    /// 缓存的「光标下是什么 / 焦点可编辑吗」。
    ///
    /// 为什么要缓存：中键回调必须**同步**决定吞不吞，而这两个事实都要 AX 查询
    /// （可能阻塞到 0.25s）。在回调里同步查是常见做法，代价是目标 app 一忙就有
    /// 可能把 tap 拖到被系统停掉。这里改成：左键按下/抬起时异步刷新，中键只读缓存。
    ///
    /// 判定规则本身（含「缓存过期 / 从未刷新时怎么办」）在 `MiddleClickGate.decide`
    /// ——那是纯逻辑、有单测。这里只管**刷新**它和**取**它。
    struct State {
        var buffer = SelectionBuffer(capacity: 20)
        var facts = MiddleClickGate.Facts()
        var captures = 0
        var pastes = 0
        /// 观察记录的落盘——那份自动维护的白名单（不含任何用户内容，见 `AXProfileStore`）。
    private let profileStore = AXProfileStore()
    /// 落盘的配置。目前只有一项：哪些 app 里**不再合成 ⌘C**（见 `Config`）。
    private let config = Config.load()
    private var profilesDirty = false

    /// 每个 app 的 AX 观察记录，决定这次值不值得为重试等下去（见 `AXRetryPolicy`）。
        /// 放在带锁的 State 里——工作队列写、状态转储从主线程读。
        var axProfiles: [String: AXRetryPolicy.Profile] = [:]
    }

    private let state = Locked(State())
    private let work = DispatchQueue(label: "midpaste.work")
    private let tap = CaptureTap()
    /// 鼠标旁边的瞬时反馈。只在**成功**时出现——见 `Pill` 类型注释里的理由。
    private let pill: Pill
    private var gate: CaptureGate
    private var watchdog: Timer?
    /// 见 `startWarmup()`。
    private var warmupTimer: Timer?
    /// 最近一次左键抬起所代表的手势。用来决定要不要走 ⌘C 兜底（见 CaptureTap.SelectionGesture）。
    private var pendingGesture: CaptureTap.SelectionGesture?
    /// AX 读不到时的兜底。**它是全仓唯一碰剪贴板的地方**，可以用 `--no-clipboard-fallback` 关掉。
    private let clipboardFallback = ClipboardFallback()
    /// 观察记录的落盘——那份自动维护的白名单（不含任何用户内容，见 `AXProfileStore`）。
    private let profileStore = AXProfileStore()
    /// 落盘的配置。目前只有一项：哪些 app 里**不再合成 ⌘C**（见 `Config`）。
    private let config = Config.load()
    private var profilesDirty = false
    var clipboardFallbackEnabled = true
    private var activationObserver: NSObjectProtocol?

    /// 已经为哪些 app 报过「焦点元素明确不是文本上下文」。
    ///
    /// **只报一次**：这句话在 Finder 里每次双击都成立，每次都报就是刷屏；
    /// 而一句都不报就等于静默跳过——那是这个项目最恨的失效方式，何况打包后
    /// 的实例不带 `--verbose`，debug 级的行根本进不了 login.log。
    /// 只在 `work` 串行队列上读写（和 `capture` 同一条队列），所以不必加锁。
    private var reportedNonTextApps: Set<String> = []

    /// 「上一个前台 app」——菜单里点历史条目时要贴回给它。见 `pasteHistory`。
    /// **只在主线程碰**：激活通知和菜单动作都在主线程上。
    private var pasteTarget: NSRunningApplication?

    /// 记下「当前前台的**别的** app」，给 `pasteHistory` 用。
    ///
    /// 两个调用时机，缺一不可：
    ///
    /// - **前台切换通知**（常驻更新）。但它只在「切换」时来——目标 app 如果从
    ///   我们启动起就一直没换过（实测就是这种情况：Chrome 一直开着），一次都不来。
    /// - **菜单打开的那一刻**（`MenuBar.menuWillOpen`）。这是兜底：实测「打开菜单」
    ///   不会把我们变成前台（只有点菜单条目才会），所以这一刻读到的还是用户的 app。
    ///
    /// 绝不允许把「我们自己」记成目标——点菜单条目后我们就是前台，那时记下来的话，
    /// 上屏就变成往自己身上打字了。
    func rememberPasteTarget() {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid() else { return }
        pasteTarget = front
    }

    /// 四指轻点这条**额外**的触发方式（读私有框架，见 `MultitouchReader`）。
    /// 默认开；`--no-four-finger-tap` 关掉。私有框架拿不到数据时它会自己降级，
    /// 其余功能一概不受影响。
    var fourFingerTapEnabled = true
    private var multitouch: MultitouchReader?
    private var fourFinger = FourFingerTapRecognizer()

    /// 上屏后停顿多久再读回校验。0 = 不校验（快）；大于 0 只影响日志的信息量，
    /// 不影响控制流（`unverifiable` 一样会停下，见 `Paster`）。
    var verifySettle: TimeInterval = 0

    init(debounce: TimeInterval = 0.2, pillDuration: TimeInterval = 2.0) {
        self.gate = CaptureGate(debounce: debounce)
        self.pill = Pill(duration: pillDuration)
        // 把上次学到的名单捡回来：否则每次开机都要重新等观察期、并且白跑几次兜底
        self.state.with { $0.axProfiles = profileStore.load() }
    }

    var isTrusted: Bool { AXAccess.isTrusted }

    @discardableResult
    func start() -> Bool {
        guard AXAccess.isTrusted else { return false }

        tap.onLeftMouseDown = { [weak self] point in
            self?.refreshFacts(at: point)
        }
        tap.onLeftMouseUp = { [weak self] point, gesture in
            guard let self else { return }
            // 去抖会把双击/三击合并成一次捕获，所以留下**最后**那次手势——
            // 双击的第二次抬起 clickState=2，正是我们需要的信号。
            self.pendingGesture = gesture
            self.scheduleCapture(at: point)
        }
        tap.onPointerMoved = { [weak self] point in
            // 让「光标下方是什么」跟上鼠标。中键的判定必须同步给出，所以不能让
            // 这个缓存只靠左键刷新——用户移到书签栏再按中键就会用到过期角色。
            self?.refreshFacts(at: point)
        }
        tap.onMiddleDown = { [weak self] point in
            self?.handleMiddleDown(at: point) ?? false
        }
        // 手势事件：一路喂给健康检查（它和触点帧是两条独立通路，可互相印证），
        // 其中 magnify 进识别器。**全部在主 run loop 上，只碰内存。**
        tap.onGestureEvent = { [weak self] type in
            guard let self else { return }
            self.multitouch?.noteGestureEvent()
            if type.rawValue == CaptureTap.magnifyEventRawValue {
                self.fourFinger.magnify(at: CACurrentMediaTime())
            }
        }

        if fourFingerTapEnabled { startFourFingerTap() }

        guard tap.start() else { return false }

        startWarmup()

        // tap 会静默死亡，定期探活并重建（只 tapEnable 未必救得回来）。
        watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.persistProfilesIfNeeded()
            self.flushStaleFourFinger()
            self.multitouch?.logFirstFrameIfNeeded()
            self.multitouch?.recoverIfFramesArrived()
            self.multitouch?.crossCheck()
            guard self.tap.isDead else { return }
            Log.shared.log("tap 静默死亡，正在重建")
            self.tap.restart()
        }
        return true
    }

    // MARK: - 四指轻点（额外的触发方式）

    /// 起私有框架的读取器。**拿不到数据时只记一条日志并降级**，不影响中键那条主路。
    private func startFourFingerTap() {
        let reader = MultitouchReader { [weak self] fingers in
            // 回调来自框架自己的线程：识别器的状态只在主线程碰，所以切回去。
            DispatchQueue.main.async { self?.ingestTouch(fingers: fingers) }
        }
        multitouch = reader
        guard reader.availability.isUsable else {
            Log.shared.log("四指轻点未启用：\(reader.statusDescription)")
            return
        }
        Log.shared.log("四指轻点已启用（四指轻点 = 把最近一次捕获贴上屏；用 --no-four-finger-tap 关掉）")
    }

    private func ingestTouch(fingers: Int) {
        let now = CACurrentMediaTime()
        if let episode = fourFinger.touch(at: now, fingers: fingers) {
            handleFourFingerEpisode(episode)
        }
    }

    /// 收尾帧丢了就把挂住的接触段收掉——**不收的话会静默失效**：
    /// 之后每次四指轻点都被算进同一段，时长越积越长，从此再也不触发。
    private func flushStaleFourFinger() {
        if let stale = fourFinger.flushIfStale(now: CACurrentMediaTime()) {
            Log.shared.debug("四指接触没有收尾帧，按最后一帧收掉（\(Int(stale.duration * 1000))ms）")
            handleFourFingerEpisode(stale)
        }
    }

    /// 判定结果不论真假都先打日志：阈值是从实测样本里量出来的，
    /// 真机手感要校准就得手里有数，不能靠猜。
    private func handleFourFingerEpisode(_ episode: FourFingerTapRecognizer.Episode) {
        let detail = String(
            format: "%.3fs / %d帧 / magnify=%d",
            episode.duration, episode.frames, episode.magnifyEvents
        )
        guard episode.isTap else {
            Log.shared.debug("四指接触 \(episode.maxFingers)指 \(detail) → 不是轻点")
            return
        }
        // **不走 `MiddleClickGate`。** 那个门禁的语义是「光标 role 只用来否决」，
        // 它成立的前提是「用户点了中键、我得判断这一下点在了什么上面」。四指轻点是
        // 用户显式做的动作、也没有"点在哪"可言——所以直接取最近一次捕获上屏。
        // 上屏那一段与中键完全共用，不合成任何 ⌘V。
        guard let text = state.read({ $0.buffer.latest?.text }) else {
            Log.shared.log("四指轻点 → 缓冲是空的，不上屏（\(detail)）")
            return
        }
        Log.shared.log("四指轻点 → 上屏 \(text.count)字符（\(detail)）")
        work.async { [weak self] in
            guard let self else { return }
            let report = Paster.inject(text, settle: self.verifySettle)
            self.state.with { $0.pastes += 1 }
            Log.shared.log("上屏结果：\(Self.describe(report.outcome))")
            if case .done = report.outcome {
                DispatchQueue.main.async { self.pill.show(.pasted) }
            }
        }
    }

    /// 给 Chromium / Electron 系的辅助功能树「提神」。
    ///
    /// 为什么必须有这个（本机实测，macOS 27.0）：
    ///
    /// | app | 冷态 `kAXFocusedUIElement` | 建好树要多久 |
    /// |---|---|---|
    /// | Finder / TextEdit 等原生 | `err=0` | 立刻 |
    /// | **VS Code（Electron）** | **`-25212`（noValue）** | **约 4 秒**（问了 40 次才成功） |
    /// | Chrome（被唤醒之后） | `err=0`，约 10ms | — |
    ///
    /// 休眠态的旁证：`windows` 返回 **0 项**、而 `focusedWindow` 有值且窗口只有 4 个
    /// 子节点 —— 树确实没建完，不是权限也不是 bug。
    ///
    /// 所以只靠「捕获失败时重试」解决不了：建树要好几秒，而用户切过去、选中、按中键
    /// 往往就发生在这几秒里，那一次的表现就是「我明明选了字，中键什么都没贴」。
    ///
    /// 两条措施：**切换前台 app 时立刻开叫、并连敲几秒**（下面），以及
    /// **每 2.5 秒一次的常驻提神**（防止它睡回去）。
    private func startWarmup() {
        warmupTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.work.async {
                // 单次、不看结果：目的只是「敲一下」，不让树睡回去
                _ = AXRead.focusedElement(retries: 0)
            }
        }

        // 切换前台 app 时立刻开叫，并连敲几秒——建树是个几秒的过程，
        // 越早开始，用户真正选中时就越可能已经就绪。
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let front = NSWorkspace.shared.frontmostApplication
            // 顺手记住「上一个用的人是谁」——菜单里点历史条目时要把它请回来。
            self.rememberPasteTarget()
            let name = front?.localizedName ?? "?"
            Log.shared.debug("前台切到 \(name) → 立刻开始叫醒它的辅助功能树")
            for delay in [0.1, 0.4, 0.9, 1.6, 2.5, 3.5, 4.5, 6.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.work.async { _ = AXRead.focusedElement(retries: 0) }
                }
            }
        }
    }

    func stop() {
        persistProfilesIfNeeded()
        watchdog?.invalidate()
        watchdog = nil
        warmupTimer?.invalidate()
        warmupTimer = nil
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        multitouch?.stop()
        tap.stop()
    }

    // MARK: - 测试钩子（`midpaste run --test-hooks`）

    /// 不合成鼠标事件也能分别验「捕获」和「上屏」这两段。
    ///
    /// 存在的理由：验证这两段本来需要往**用户的 app** 里注入鼠标事件，而那正是
    /// 这个工具自己防着的事——测试工具不该比产品更粗暴。有了钩子，就能用一个
    /// 受控的靶子（TextEdit）走完 `AXCapture.read` → buffer → `Paster.inject`
    /// 全链路，只在中间替掉「中键」这一个触发源。
    ///
    /// 唯一没被它覆盖的就是「事件 tap 真的收到了中键」——那段是机械的，而它的
    /// 判定逻辑已经在 `MiddleClickGate` 的单测里钉住了。
    func forceCapture() {
        capture(startedAt: CFAbsoluteTimeGetCurrent())
    }

    func forcePaste() {
        guard let text = state.read({ $0.buffer.latest?.text }) else {
            Log.shared.log("测试钩子：缓冲区为空，无可上屏内容")
            return
        }
        Log.shared.log("测试钩子：强制上屏 \(text.count)字符")
        work.async { [weak self] in
            guard let self else { return }
            let report = Paster.inject(text, settle: self.verifySettle)
            self.state.with { $0.pastes += 1 }
            Log.shared.log("上屏结果：\(Self.describe(report.outcome))")
        }
    }

    func clearBuffer() {
        state.with { $0.buffer.clear() }
    }

    /// 菜单里最多列几条历史。取 5 是用户要的「最新 5 次复制」
    /// ——再多菜单就长得不像个菜单了。
    static let historyMenuCount = 5

    /// 从菜单里点某一条历史 → 把那条贴上屏。
    ///
    /// 传的是**内容本身**而不是下标：菜单是打开那一刻拍的快照，而捕获随时可能
    /// 发生（比如用户选完字立刻去点菜单栏，那次捕获会在菜单开着的时候才落到缓冲里）。
    /// 用下标的话，点下去贴出来的可能就不是刚才那一行显示的东西了。
    ///
    /// **为什么要先把上一个 app 请回前台**（实测，2026-10-04）：
    /// 点菜单条目会让**我们自己**变成前台 app（`.accessory` 的 bundle 也一样，
    /// 只有「打开菜单」那一下不会）。而合成按键是发给**前台 app** 的——不把它请回来，
    /// 字就贴进我们自己这儿，日志还会报「成功（keyboard）」，是典型的静默失效。
    /// 所以：记住上一个非自己的前台 app（`rememberPasteTarget`），点条目时 activate 它，
    /// **确认它真的回到前台**再贴；回不来就明说放弃，绝不往自己身上打字。
    func pasteHistory(_ text: String) {
        guard !text.isEmpty else { return }
        guard let target = pasteTarget, !target.isTerminated else {
            Log.shared.log("菜单栏 → 上屏历史被放弃：没有可用的目标 app（菜单打开时没有别的 app 在前台）")
            return
        }
        // 菜单还开着，等它收掉再动前台，免得跟菜单跟踪的收尾打架。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            // `activateIgnoringOtherApps` 在 macOS 14 起已被废弃且无效果——能不能激活
            // 由系统的「协作式激活」决定。这里是在用户点我们菜单的同一个动作里发的，
            // 属于有用户意图的激活，正常会被允许。
            let activated = target.activate(from: .current, options: [])
            Log.shared.debug("菜单栏 → 请回前台 \(target.localizedName ?? "?") activate=\(activated)")
            self.pasteWhenFrontmost(text, target: target, deadline: Date().addingTimeInterval(0.8))
        }
    }

    /// 等目标 app 真的回到前台（最多 `deadline`），到了就上屏。
    ///
    /// 为什么要等而不是直接贴：`activate` 是异步的，立刻贴的话按键可能还在路上
    /// 就发出去了，落点就是我们自己。宁可多等几十毫秒。
    private func pasteWhenFrontmost(_ text: String, target: NSRunningApplication, deadline: Date) {
        let front = NSWorkspace.shared.frontmostApplication
        guard front?.processIdentifier != target.processIdentifier else {
            Log.shared.log("菜单栏 → 上屏历史 \(text.count)字符 到 \(target.localizedName ?? "?")")
            work.async { [weak self] in
                guard let self else { return }
                let report = Paster.inject(text, settle: self.verifySettle)
                self.state.with { $0.pastes += 1 }
                Log.shared.log("上屏结果：\(Self.describe(report.outcome))")
                if case .done = report.outcome {
                    DispatchQueue.main.async { self.pill.show(.pasted) }
                }
            }
            return
        }
        guard Date() < deadline else {
            Log.shared.log("菜单栏 → 上屏历史被放弃：前台没能回到 \(target.localizedName ?? "?")"
                + "（现在是我们自己 / \(front?.localizedName ?? "?")），不往自己身上打字")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.pasteWhenFrontmost(text, target: target, deadline: deadline)
        }
    }

    func snapshot() -> StateSnapshot {
        let now = CFAbsoluteTimeGetCurrent()
        return state.read { s in
            StateSnapshot(
                latestLength: s.buffer.latest?.text.count,
                latestSource: s.buffer.latest?.sourceAppName,
                recent: Array(s.buffer.history.prefix(Self.historyMenuCount)),
                historyCount: s.buffer.history.count,
                captures: s.captures,
                pastes: s.pastes,
                factsAge: s.facts.at == 0 ? nil : now - s.facts.at,
                cursorRole: s.facts.cursorRole,
                editable: s.facts.editable,
                axProfiles: s.axProfiles
                    .map { (bundle: $0.key, profile: $0.value) }
                    .sorted { $0.profile.successes + $0.profile.consecutiveFailures
                            > $1.profile.successes + $1.profile.consecutiveFailures }
            )
        }
    }

    struct StateSnapshot {
        var latestLength: Int?
        var latestSource: String?
        /// 最近捕获的几条（新的在前，最多 `historyMenuCount` 条）。
        /// 菜单拿它列「最近复制的内容」，点一条就上屏那一条。
        var recent: [SelectionEntry] = []
        var historyCount: Int
        var captures: Int
        var pastes: Int
        /// nil = 门禁缓存**从来没刷新过**。别用 0 表示「没刷新」——`CFAbsoluteTime`
        /// 的零点在 2001 年，减出来是八亿多秒的假数字。
        var factsAge: Double?
        var cursorRole: String?
        var editable: Bool?
        /// 每个 app 的 AX 观察记录 + 当前预算。用来**看见**自适应在发生。
        var axProfiles: [(bundle: String, profile: AXRetryPolicy.Profile)] = []
    }

    // MARK: - 捕获（主队列排期 → work 队列执行）

    private func scheduleCapture(at point: CGPoint) {
        let now = CFAbsoluteTimeGetCurrent()
        let deadline = gate.mouseUp(at: now)
        let delay = max(0, deadline - now)

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            // 期间又抬起过（双击/三击）→ 期限被推后，这次不采
            guard self.gate.shouldFire(at: CFAbsoluteTimeGetCurrent()) else { return }
            let gesture = self.pendingGesture
            self.pendingGesture = nil
            self.capture(startedAt: CFAbsoluteTimeGetCurrent(), gesture: gesture)
        }
    }

    private func capture(startedAt: CFAbsoluteTime, gesture: CaptureTap.SelectionGesture? = nil) {
        work.async { [weak self] in
            guard let self else { return }
            let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let budget = self.axBudget(for: frontBundle)
            if let gesture {
                // 长按和拖拽可能 didDrag/clickState 完全一样，所以要单独记按住时长
                let firstDrag = gesture.timeToFirstDrag.map { String(format: "%.2fs", $0) } ?? "无"
                Log.shared.debug(String(
                    format: "手势：拖拽=%@ 移动=%.1fpx 连击=%d 按住=%.2fs 起步=%@",
                    gesture.didDrag ? "是" : "否", gesture.dragDistance,
                    gesture.clickState, gesture.heldSeconds, firstDrag
                ))
            }
            var capture = AXCapture.read(
                startedAt: startedAt, retries: budget.retries, retryDelay: budget.delay
            )

            // 记下这次观察，下次就知道该给多少耐心
            if let frontBundle {
                var justBecameBlind = false
                var streak = 0
                var lostReliability = false
                self.state.with { s in
                    var profile = s.axProfiles[frontBundle] ?? AXRetryPolicy.Profile()
                    let wasBlind = profile.consecutiveFailures >= AXRetryPolicy.blindAfterFailures
                    let wasReliable = profile.textCaptures > 0
                    AXRetryPolicy.record(
                        elementFound: capture.axElementFound, text: capture.text, into: &profile
                    )
                    s.axProfiles[frontBundle] = profile
                    self.profilesDirty = true
                    streak = profile.consecutiveFailures
                    justBecameBlind = !wasBlind
                        && profile.consecutiveFailures >= AXRetryPolicy.blindAfterFailures
                    // 曾经被判「AX 可靠」、现在连续读不到——撤销它，把兜底放回来
                    lostReliability = wasReliable && profile.textCaptures == 0
                }
                // 只在「刚刚判定」时喊一声，不然每次捕获都刷屏
                if justBecameBlind {
                    Log.shared.log("AX 判定：\(capture.appName ?? frontBundle) 连续 \(streak) 次"
                        + "拿不到焦点元素 —— 按「辅助功能失明」处理，以后不再为它干等，"
                        + "直接走 ⌘C 兜底")
                }
                if lostReliability {
                    Log.shared.log("AX 判定：\(capture.appName ?? frontBundle) 连续读不到文字 —— "
                        + "撤销「AX 可靠」，重新允许 ⌘C 兜底（名单会自愈）")
                }
            }

            // ⌘C 兜底 = **三类触发条件** × **两道闸门**。
            //
            // 触发条件（满足任一）：
            //   ① AX 什么都没读到（微信 / kitty 这类没实现 AX 的 app）
            //   ② AX 读到了但**结构上不保真**：`SelectionReadChoice` 拿选区范围长度
            //      一量发现短了（实测飞书 211 vs 真值 220，段内软换行被拍平）
            //   ③ 你把某个 app 放进了 config.json 的 `preferClipboardFor`（逃生口）
            //
            // 闸门（都得过）：
            //   第一道：这个手势可能真的选中了东西（拖拽过、或双击/三击）。单击不可能
            //     产生选区，而兜底会动用户的剪贴板，不值得为每次点光标都跑一遍。
            //   第二道（2026-10-05 加的）：**手势可能选中 ≠ 这里有文字可选**。
            //     Finder 里双击文件夹/空白处满足第一道闸门，但那里的焦点元素
            //     （实测 role=AXList）根本不是文本上下文，喂它一下 ⌘C 会响系统提示音。
            //     细节见 `ClipboardFallbackPolicy.allowsFallback(elementFound:editable:)`。
            //
            // 两道闸门与 app 无关，所以它是「全局兜底」而不是白名单。
            let axMissing = capture.text == nil
            let structurallyShort = capture.missingUnits > 0
            let prefersClipboard = self.config.prefersClipboardFallback(for: frontBundle)
            let gestureAllowsFallback = gesture?.couldHaveSelected ?? false
            let axAllowsFallback = ClipboardFallbackPolicy.allowsFallback(
                elementFound: capture.axElementFound, editable: capture.editable
            )
            if axMissing || structurallyShort || prefersClipboard,
               self.clipboardFallbackEnabled,
               gestureAllowsFallback, axAllowsFallback,
               self.config.allowsClipboardFallback(for: frontBundle),
               self.allowsClipboardFallback(for: frontBundle) {
                let before = capture.text?.utf16.count ?? 0
                // 只有**更完整**才替换：兜底自己也会失败（复制被菜单吃掉、没有可复制
                // 的东西），这时留着 AX 那份，别把一次成功的捕获换成空手。
                if let text = self.clipboardFallback.captureSelection(), !text.isEmpty,
                   text.utf16.count > before {
                    let front = NSWorkspace.shared.frontmostApplication
                    capture.text = text
                    capture.bundleID = front?.bundleIdentifier
                    capture.appName = front?.localizedName
                    capture.viaClipboardFallback = true
                    capture.missingUnits = 0
                    capture.readRoute = nil
                    capture.readSummary = (capture.readSummary.map { $0 + " → " } ?? "")
                        + "⌘C 兜底=\(text.utf16.count)"
                }
            } else if capture.text == nil, self.clipboardFallbackEnabled,
                      gestureAllowsFallback, !axAllowsFallback {
                // **别静默跳过**：不然「为什么这次没兜底」又得靠猜。每个 app 只报一次，
                // 并且用 `log`（不是 debug）——部署形态不带 --verbose，debug 进不了日志。
                let key = capture.bundleID ?? frontBundle ?? "?"
                if !self.reportedNonTextApps.contains(key) {
                    self.reportedNonTextApps.insert(key)
                    Log.shared.log("⌘C 兜底：跳过 —— \(capture.appName ?? key) 的焦点元素"
                        + "明确不是文本上下文（role=\(capture.role ?? "?")），"
                        + "不再为它合成 ⌘C（每个 app 只报一次）")
                }
            }
            // 延迟要覆盖兜底那一段，否则日志会报一个偏小的数，把「慢」藏起来
            capture.latencyMS = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000

            let outcome = self.state.with { s in
                guard let text = capture.text else { return SelectionBuffer.OfferOutcome.ignoredEmpty }
                let result = s.buffer.offer(SelectionEntry(
                    text: text,
                    sourceBundleID: capture.bundleID,
                    sourceAppName: capture.appName
                ))
                if result == .appended { s.captures += 1 }
                return result
            }

            switch outcome {
            case .appended:
                // pill 是「**新内容**进来了」的信号，所以只有真的换了内容才闪。
                DispatchQueue.main.async { self.pill.show(.copied) }
                Log.shared.log("捕获 \(capture.text?.count ?? 0)字符 "
                    + "← \(capture.appName ?? capture.bundleID ?? "?") "
                    + "[\(capture.role ?? "?")] \(Self.ms(capture.latencyMS))ms"
                    + capture.retryNote
                    + (capture.readSummary.map { " · \($0)" } ?? ""))
                // 量出来短了、而且没能补回来 —— 这是**结构性不保真**的现场，
                // 必须留痕：这种「读到了但少东西」是最容易静默下去的一类 bug。
                if capture.missingUnits > 0 {
                    Log.shared.log("⚠️ 这次读法少了 \(capture.missingUnits) 个单元："
                        + "选区范围 \(capture.expectedUnits ?? -1)，只读到 "
                        + "\(capture.text?.utf16.count ?? 0)"
                        + " —— 这个 app 的某条 AX 读法把换行拍平了")
                }
            case .refreshed:
                // **同内容不闪 pill。** `SelectionBuffer` 的契约写着：返回 `.refreshed`
                // 就是「捕获发生了但内容没变」，pill 不该为它再闪一次——闪了就是假信号。
                // 实测来源（2026-10-04）：双击视频进全屏时，AX 会被反复读回同一段选区，
                // 于是用户看到「明明没复制，鼠标旁却闪了已复制」。
                Log.shared.debug("捕获：同内容，缓冲未变 \(capture.text?.count ?? 0)字符")
            case .ignoredEmpty:
                Log.shared.debug("捕获：空选区/读不到（\(capture.failureReason ?? "空")）\(capture.retryNote)，缓冲未变")
            }
        }
    }

    /// 刷新门禁事实。左键按下和抬起都会调——按下这次通常意味着用户已经切到
    /// 目标 app 了，抬起那次则紧接着一次可能的捕获或中键粘贴。
    private func refreshFacts(at point: CGPoint) {
        work.async { [weak self] in
            guard let self else { return }
            let roles = AXRead.rolesAtCursor(point)
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let budget = self.axBudget(for: front)
            // 门禁刷新在每次左键按下都会跑，所以对失明的 app 尤其不能干等
            let focus = AXRead.focusedFacts(at: point, retries: budget.retries, retryDelay: budget.delay)
            self.state.with { s in
                s.facts = MiddleClickGate.Facts(
                    cursorRoles: roles,
                    editable: focus.editable,
                    cursorOverFocusedElement: focus.cursorOverFocusedElement,
                    bundleID: front,
                    at: CFAbsoluteTimeGetCurrent()
                )
            }
            Log.shared.debug("门禁事实刷新：光标链=\(roles.isEmpty ? "空" : roles.joined(separator: " ← "))"
                + " 焦点可写=\(String(describing: focus.editable))"
                + " 光标在焦点元素上=\(Self.describeTri(focus.cursorOverFocusedElement))")
        }
    }

    /// 三态事实的日志写法：nil 是「说不清」，**不能**和 false 混着写。
    private static func describeTri(_ value: Bool?) -> String {
        guard let value else { return "说不清" }
        return value ? "是" : "否"
    }

    // MARK: - 中键（主队列，必须同步且极快）

    private func handleMiddleDown(at point: CGPoint) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()

        // 判定全部交给纯逻辑（有单测），这里只负责取状态和打日志。
        let outcome = state.read { s -> (decision: MiddleClickGate.Decision, detail: String) in
            let fresh = s.facts.isFresh(now: now)
            let chain = s.facts.cursorRoles.isEmpty
                ? "空" : s.facts.cursorRoles.joined(separator: " ← ")
            let detail = "光标链=\(chain)"
                + " 焦点可写=\(s.facts.editable.map { $0 ? "是" : "否" } ?? "说不清")"
                + " 光标在焦点元素上=\(Self.describeTri(s.facts.cursorOverFocusedElement))"
                + " app=\(s.facts.bundleID ?? "?")"
                + (fresh ? "" : "（缓存\(s.facts.at > 0 ? "已过期" : "从未刷新")）")
            return (
                MiddleClickGate.decide(latest: s.buffer.latest?.text, facts: s.facts, now: now),
                detail
            )
        }

        guard case .paste(let text) = outcome.decision else {
            var reason = "?"
            if case .passThrough(let r) = outcome.decision { reason = r.rawValue }
            Log.shared.debug("中键 → 放行（\(reason)）  \(outcome.detail)")
            return false
        }

        Log.shared.log("中键 → 接管，上屏 \(text.count)字符  \(outcome.detail)")
        // 吞掉这次中键，然后异步上屏。**上屏绝不能在这个回调里做。**
        work.async { [weak self] in
            guard let self else { return }
            let report = Paster.inject(text, settle: self.verifySettle)
            self.state.with { $0.pastes += 1 }
            Log.shared.log("上屏结果：\(Self.describe(report.outcome))")
            if case .done = report.outcome {
                DispatchQueue.main.async { self.pill.show(.pasted) }
            }
        }
        return true
    }

    // MARK: - 格式化

    /// 这个 app 现在该给多少重试预算。
    ///
    /// 键用**前台 app 的 bundle id**：AX 失败时我们手里没有元素、也就没有 bundle id，
    /// 而 `NSWorkspace.frontmostApplication` 不依赖 AX，恰好补上这一环。
    /// 要不要为这个 app 走 ⌘C 兜底——也就是那份自动维护的白名单。
    /// 判据是「AX 从它这里读出过文字吗」，见 `AXRetryPolicy`。
    private func allowsClipboardFallback(for bundleID: String?) -> Bool {
        state.read { s in
            AXRetryPolicy.allowsClipboardFallback(
                for: bundleID.flatMap { s.axProfiles[$0] } ?? AXRetryPolicy.Profile()
            )
        }
    }

    /// 把名单写回磁盘。只在有变化时写，而且由看门狗定期调用——
    /// 每次捕获都写一遍就是每次点击一次磁盘 IO。
    func persistProfilesIfNeeded() {
        guard profilesDirty else { return }
        profilesDirty = false
        profileStore.save(state.read { $0.axProfiles })
    }

    private func axBudget(for bundleID: String?) -> AXRetryPolicy.Budget {
        state.read { s in
            let profile = bundleID.flatMap { s.axProfiles[$0] } ?? AXRetryPolicy.Profile()
            return AXRetryPolicy.budget(for: profile)
        }
    }

    private static func ms(_ value: Double) -> String { String(format: "%.1f", value) }

    static func describe(_ outcome: InjectionOutcome) -> String {
        switch outcome {
        case .done(let channel): return "成功（\(channel.rawValue)）"
        case .noFocusElement(let reason): return "拿不到焦点元素：\(reason)"
        case .notEditable(let role): return "拒绝：焦点不是可编辑控件（\(role)）"
        case .failed(let reason): return "失败：\(reason)"
        }
    }
}
