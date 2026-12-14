import ApplicationServices

import CoreGraphics
import Foundation
import MidPasteAX
import MidPasteCore

/// 上屏。**永不碰系统剪贴板**——没有 ⌘V 这一级。
///
/// 两级的**顺序与回落规则**：
///
/// - ① 键盘事件（主）——绝大多数 app 都吃，但没有回执。
/// - ② AX 直写（备）——有读回校验，但不少 app 会「假装接受」。
///
/// 回落只在**硬失败**（事件构造不出来 / 属性不可写 / API 报错）时发生。
/// **`unverifiable` 一律停下，不往下试**——这是防「双重粘贴」的关键：
/// 键盘事件已经发出去了，只是我们没回执；这时再去 AX 写一遍就会贴两份。
enum Paster {
    /// 一次上屏尝试的详细记录，供日志与 M1 之后的诊断用。
    struct Report {
        var outcome: InjectionOutcome
        var attempts: [(InjectionChannel, InjectionPlanner.StepResult)]
        var refusedRole: String?
    }

    @discardableResult
    static func inject(_ text: String, settle: TimeInterval = 0) -> Report {
        var attempts: [(InjectionChannel, InjectionPlanner.StepResult)] = []

        guard !text.isEmpty else {
            return Report(outcome: .done(.keyboardEvents), attempts: [], refusedRole: nil)
        }

        // 安全输入（密码框）开着时，系统会**抑制合成键盘事件**——贴不进去，
        // 而且是静默的。这时直接拒绝：往密码框里塞选区本来也不该做。
        if SecureInput.isEnabled {
            Log.shared.log("上屏被拒：当前处于 secure input（密码框），合成按键会被系统抑制")
            return Report(
                outcome: .failed(reason: "secure input 开启，合成按键被系统抑制"),
                attempts: [],
                refusedRole: nil
            )
        }

        let focus = AXRead.focusedElement()
        let element = focus.element
        let editable = element.flatMap { AXRead.looksEditable($0) }
        let role = element.flatMap { AXRead.role(of: $0) }

        guard case .attempt(let channels) = InjectionPlanner.plan(
            focusFound: element != nil, editable: editable
        ) else {
            let name = role ?? "unknown"
            Log.shared.log("上屏被拒：焦点不是可编辑控件 role=\(name)")
            return Report(outcome: .notEditable(role: name), attempts: [], refusedRole: name)
        }

        for channel in channels {
            switch channel {
            case .keyboardEvents:
                attempts.append((channel, tryKeyboard(text, element: element, settle: settle)))

            case .accessibility:
                guard let element else {
                    attempts.append((channel, .failed))
                    continue
                }
                let verdict = AXWrite.setSelectedText(text, into: element)
                Log.shared.debug("上屏 ax: \(verdict.label)")
                attempts.append((channel, InjectionPlanner.stepResult(for: verdict)))
            }

            // succeeded 与 unverifiable 都停：见类型注释里的「防双重粘贴」。
            if attempts.last?.1.isSuccess == true { break }
        }

        let outcome = InjectionPlanner.finalize(attempts)
        return Report(outcome: outcome, attempts: attempts, refusedRole: nil)
    }

    /// 键盘事件的**唯一**一级没有回执。有 AXValue 可读时顺手验一次——
    /// 验到「变了」是确凿的成功；验到「没变」不代表失败（可能只是还没处理完），
    /// 所以两种都停在这一级，只是日志里区分开。
    private static func tryKeyboard(
        _ text: String,
        element: AXUIElement?,
        settle: TimeInterval
    ) -> InjectionPlanner.StepResult {
        let before = element.flatMap { AXRead.value($0).value }

        guard KeySynthesizer.type(text) else {
            Log.shared.log("上屏 keyboard: 事件构造失败，回落到下一级")
            return .failed
        }

        if settle > 0 { usleep(useconds_t(settle * 1_000_000)) }

        let events = KeySynthesizer.eventCount(for: text)
        if let before, let element, let after = AXRead.value(element).value {
            if before != after {
                Log.shared.debug("上屏 keyboard: ok（读回校验通过） \(text.count)字符/\(events)事件")
                return .succeeded
            }
            Log.shared.debug("上屏 keyboard: 已发送但读回无变化 \(text.count)字符/\(events)事件（可能尚未处理）")
            return .unverifiable
        }

        Log.shared.debug("上屏 keyboard: 已发送（控件不暴露 AXValue，无从校验） \(text.count)字符/\(events)事件")
        return .unverifiable
    }
}
