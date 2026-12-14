import AppKit
import CoreGraphics
import Foundation
import MidPasteCore

/// `watch` 模式：挂 tap，用户在日常 app 里逐个选字，如实记录 AX 到底能不能读到。
///
/// 三条并发纪律，一条都不能松：
///
/// 1. **tap 回调里不做 AX 查询、不做任何可能阻塞的事。** 回调超时 → 系统停掉
///    tap → 探针静默失效。所以回调只判断事件类型、更新门禁、派发任务。
/// 2. **AX 查询和 `SelectionBuffer` 都关在 `axQueue` 这一个串行队列里。**
///    既避免阻塞主 run loop，也避免跨队列共享可变状态。
/// 3. **门禁状态（`CaptureGate`）只在主队列上碰。** 它记录的是鼠标事件的时间线。
final class Watcher {
    private var gate: CaptureGate
    private let recorder: NDJSONRecorder
    private let writeTest: Bool

    /// 这里放的是真的 `SelectionBuffer`——探针顺便把 Core 的语义跑一遍，
    /// 而不是另写一套简化逻辑。
    private var buffer = SelectionBuffer(capacity: 20)

    private let axQueue = DispatchQueue(label: "midpaste.probe.ax")
    private let tap = ProbeTap()

    private var capturedCount = 0
    private var watchdog: Timer?

    init(debounce: TimeInterval, writeTest: Bool, recorder: NDJSONRecorder) {
        self.gate = CaptureGate(debounce: debounce)
        self.writeTest = writeTest
        self.recorder = recorder
    }

    func run() {
        guard AXProbe.isTrusted else {
            print("❌ 没有辅助功能权限，探针读不到任何东西。")
            print("   先跑 `midpaste-probe doctor`。")
            exit(1)
        }

        tap.onEvent = { [weak self] type, event in self?.handle(type: type, event: event) }
        guard tap.start() else {
            print("❌ CGEventTap 创建失败（几乎总是权限问题）。先跑 `midpaste-probe doctor`。")
            exit(1)
        }

        printHeader()

        // tap 会静默死亡，尤其是睡眠唤醒之后。只 tapEnable 未必救得回来。
        watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.tap.isDead else { return }
            print("⚠️  tap 静默死亡，正在重建…")
            self.tap.restart()
        }

        CFRunLoopRun()
    }

    private func printHeader() {
        print("MidPaste 探针 · watch")
        print(String(repeating: "─", count: 96))
        print("去抖 \(Int(gate.debounce * 1000))ms   原地写回测试: \(writeTest ? "开" : "关")")
        print("在任意 app 里用鼠标选一段文字（拖选、双击、三击都行），或 ⇧+方向键。")
        print("记录里**永不写入选中的内容**，只有长度和判读结果。Ctrl+C 结束。")
        print("记录文件: \(recorder.url.path)")
        print(String(repeating: "─", count: 96))
        print(
            Format.pad("  结果", 8) + Format.pad("app", 22) + Format.pad("role", 15)
                + Format.pad("光标role", 14) + Format.padLeft("长度", 6) + "  "
                + Format.pad("可写", 6) + Format.pad("原地写回", 12) + Format.padLeft("延迟", 8)
        )
        print(String(repeating: "─", count: 96))
    }

    // MARK: - 事件分发（主 run loop，必须无阻塞）

    private func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .leftMouseUp:
            scheduleMouseCapture(at: event.location)

        case .keyDown:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if ProbeTap.isSelectionExtending(flags: event.flags, keyCode: keyCode) {
                // 键盘选区不走鼠标抬起：取消待办，立刻采一次
                gate.cancel()
                capture(trigger: "keyboard")
            }

        case .otherMouseDown:
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            guard button == 2 else { return }
            observeMiddleClick(at: event.location)

        default:
            break
        }
    }

    private func scheduleMouseCapture(at point: CGPoint) {
        let now = CFAbsoluteTimeGetCurrent()
        let deadline = gate.mouseUp(at: now)
        let delay = max(0, deadline - now)

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            // 期间又抬起了一次（双击/三击）→ 期限已被推后，这次不采
            guard self.gate.shouldFire(at: CFAbsoluteTimeGetCurrent()) else { return }
            self.capture(trigger: "mouse", cursor: point)
        }
    }

    private func capture(trigger: String, cursor: CGPoint? = nil) {
        let started = CFAbsoluteTimeGetCurrent()
        axQueue.async { [weak self] in
            guard let self else { return }
            let snap = AXProbe.snapshot(
                trigger: trigger, attemptWrite: self.writeTest, startedAt: started, cursor: cursor
            )
            let outcome = self.apply(snap)
            self.recorder.write(self.recorder.makeFields(from: snap, outcome: outcome))
            let summary = self.bufferSummary()
            DispatchQueue.main.async { self.report(snap: snap, outcome: outcome, bufferSummary: summary) }
        }
    }

    /// 走真的 `SelectionBuffer`，让 Core 的规则在这里生效。
    private func apply(_ snap: AXProbe.Snapshot) -> String {
        guard snap.selectedReadable, let text = snap.selectedText else { return "unreadable" }
        let entry = SelectionEntry(
            text: text, sourceBundleID: snap.bundleID, sourceAppName: snap.appName
        )
        switch buffer.offer(entry) {
        case .ignoredEmpty: return "ignoredEmpty"
        case .refreshed: return "refreshed"
        case .appended: return "appended"
        }
    }

    private func bufferSummary() -> String {
        guard let latest = buffer.latest else { return "空" }
        return "\(latest.text.count)c"
    }

    /// 中键只**观察**，不粘贴——M0 不接管任何东西。
    /// 顺带把光标 role 记下来：那是 `MiddlePastePolicy` 的唯一位置信号。
    private func observeMiddleClick(at point: CGPoint) {
        axQueue.async { [weak self] in
            guard let self else { return }
            let latest = self.buffer.latest
            let cursorRole = AXProbe.roleAtCursor(point)
            let facts = AXProbe.focusedFacts(at: point)
            let verdict = PasteDecision.shouldPaste(
                cursorRole: cursorRole,
                cursorOverFocusedElement: facts.cursorOverFocusedElement,
                focusedEditable: { facts.editable }
            )
            let summary = latest.map { "\($0.text.count)c" } ?? "空"

            DispatchQueue.main.async {
                let gateText = verdict ? "会粘贴" : "会放行"
                let overText = facts.cursorOverFocusedElement.map { $0 ? "是" : "否" } ?? "说不清"
                print(
                    "🖱  中键 button2 → 缓冲区 \(Format.pad(summary, 8))"
                        + "光标role=\(Format.pad(cursorRole ?? "nil", 14))"
                        + "焦点可写=\(Format.pad(facts.editable.map { $0 ? "是" : "否" } ?? "说不清", 8))"
                        + "光标在焦点元素上=\(Format.pad(overText, 8))"
                        + "门禁判定: \(gateText)   [探针不粘贴]"
                )
            }
        }
    }

    // MARK: - 打印（主队列）

    private func report(snap: AXProbe.Snapshot, outcome: String, bufferSummary: String) {
        let tag: String
        switch outcome {
        case "appended":
            capturedCount += 1
            tag = "✅ 新捕获"
        case "refreshed":
            tag = "＝ 同内容"
        case "ignoredEmpty":
            tag = "○ 空选区"
        default:
            tag = "✖ 读不到"
        }

        let app: String
        if let name = snap.appName {
            app = "\(name)"
        } else if let error = snap.focusError {
            app = "AXError \(error.rawValue)"
        } else {
            app = "—"
        }

        let write = snap.writeVerdict.map(\.label) ?? "—"
        let line = Format.pad("  " + tag, 12)
            + Format.pad(app, 22)
            + Format.pad(snap.role ?? "—", 15)
            + Format.pad(snap.cursorRole ?? "—", 14)
            + Format.padLeft("\(snap.selectedLength)", 6) + "  "
            + Format.pad(snap.selectedSettable ? "是" : "否", 6)
            + Format.pad(write, 12)
            + Format.padLeft(Format.ms(snap.latencyMS) + "ms", 8)
            + "   buf=\(bufferSummary)"
        print(line)

        if !snap.selectedReadable {
            let hint: String
            switch snap.focusError?.rawValue {
            case -25211: hint = "（无权限）"
            case -25204: hint = "（目标无响应/超时）"
            case nil: hint = "（AX 读到属性但拿不到文本——该 app 不暴露 AXSelectedText）"
            default: hint = ""
            }
            print("              ↳ 这个 app 不给 AXSelectedText \(hint)")
        }
    }
}
