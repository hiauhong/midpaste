import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import MidPasteCore

/// AX 读不到选区时的兜底：**让那个 app 自己复制一次**，我们从剪贴板取走，再把原内容放回去。
///
/// 微信、kitty 这类 app **根本没实现辅助功能接口**（实测：微信整棵树 217 个元素里
/// 188 个是菜单项，没有任何元素支持 `AXSelectedText`），所以 AX 那条路永远读不到。
/// 唯一的办法就是 ⌘C。
///
/// ## ⚠️ 这是全仓唯一允许碰 `NSPasteboard` 的地方
///
/// 有测试扫源码守着（`ContractTests`）：别的文件出现剪贴板 API 会让 `swift test` 直接失败。
/// 因为「不占系统剪贴板」是这个工具的核心承诺，而这个兜底是唯一的例外。
///
/// 顺带把口子钉死：**这里只允许合成 ⌘C，永远不许合成 ⌘V。** 上屏路径绝不能依赖
/// 剪贴板——那会把「临时占用→恢复」那套竞态重新引回主路径，而那是被刻意砍掉的。
final class ClipboardFallback {
    /// 给合成事件打的标记：让别的组件能认出这是我们的，而不是用户真的按了 ⌘C。
    static let syntheticTag: Int64 = 0x4D50_434C   // "MPCL"

    /// ⌘C 之后等剪贴板变化的上限。太短会在慢 app 上漏，太长会拖住捕获。
    private let waitTimeout: TimeInterval = 0.35
    private let pollInterval: TimeInterval = 0.015

    /// 读剪贴板当前的纯文本。给 `fallback-probe` 比对哨兵用——
    /// 这样那个探针也不必自己碰 NSPasteboard，例外就真的只有这一个文件。
    func currentPlainText() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    /// 读一次当前选区。成功返回文字；失败（没东西可复制 / ⌘C 没生效）返回 nil。
    ///
    /// 调用方必须确保这不在事件 tap 回调里跑——它会睡最多 350ms。
    func captureSelection() -> String? {
        // 用户还按着修饰键时别掺和：合成的 ⌘C 会和手指底下的修饰键叠在一起
        guard modifiersReleased() else {
            Log.shared.debug("⌘C 兜底：用户仍按着修饰键，跳过")
            return nil
        }
        guard let key = Self.keyCode(for: "c") else {
            Log.shared.log("⌘C 兜底：当前键盘布局上找不到能打出发出 c 的键——跳过")
            return nil
        }

        let pasteboard = NSPasteboard.general
        let snapshot = snapshotItems(pasteboard)
        let before = pasteboard.changeCount

        guard postCommandC(key: key) else { return nil }

        // 等目标 app 把内容放进剪贴板
        var wroteAt: Int?
        let deadline = Date().addingTimeInterval(waitTimeout)
        while Date() < deadline {
            let now = pasteboard.changeCount
            if now != before { wroteAt = now; break }
            usleep(useconds_t(pollInterval * 1_000_000))
        }

        let text = wroteAt != nil ? pasteboard.string(forType: .string) : nil

        // 恢复，或者放弃恢复——判定在 Core 里，有单测（判错会覆盖用户刚复制的东西）
        switch ClipboardRestoreDecision.decide(wroteAt: wroteAt, now: pasteboard.changeCount) {
        case .restore:
            restore(pasteboard, snapshot)
            Log.shared.debug("⌘C 兜底：取到 \(text?.count ?? 0) 字符，剪贴板已复原")
        case .keepUserContent(let now):
            Log.shared.log("⌘C 兜底：期间剪贴板被别人改过（\(wroteAt ?? -1) → \(now)），"
                + "放弃恢复，留着用户的内容")
        case .nothingWritten:
            Log.shared.debug("⌘C 兜底：剪贴板没变化——这个 app/位置没有可复制的东西")
        }
        return text
    }

    // MARK: - 合成 ⌘C

    private func modifiersReleased() -> Bool {
        CGEventSource.flagsState(.combinedSessionState)
            .intersection([.maskAlternate, .maskShift, .maskControl, .maskCommand])
            .isEmpty
    }

    private func postCommandC(key: CGKeyCode) -> Bool {
        guard
            let source = CGEventSource(stateID: .combinedSessionState),
            let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        else { return false }

        down.flags = .maskCommand
        up.flags = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    /// 当前键盘布局上「打出这个字符」的那个物理键。
    ///
    /// **不能写死 `kVK_ANSI_C`**——那是 QWERTY 上的位置。Dvorak 上物理键 9 打出来的
    /// 是 "k"，写死的话合成的 ⌘C 会变成 ⌘K、哪儿都没复制到，而日志还报着成功。
    /// 所以这里问布局，不问 QWERTY。
    static func keyCode(for character: String) -> CGKeyCode? {
        guard
            let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let layoutPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }

        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPointer).takeUnretainedValue() as Data
        return layoutData.withUnsafeBytes { raw -> CGKeyCode? in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                return nil
            }
            let keyboardType = UInt32(LMGetKbdType())
            for code in CGKeyCode(0)..<CGKeyCode(128) {
                let produced = Self.printedCharacter(
                    by: code, layout: layout, keyboardType: keyboardType
                )
                if produced == character { return code }
            }
            return nil
        }
    }

    /// 某个物理键在当前布局上打出的字符串（无修饰键、不处理 dead key）。
    private static func printedCharacter(
        by code: CGKeyCode,
        layout: UnsafePointer<UCKeyboardLayout>,
        keyboardType: UInt32
    ) -> String? {
        var deadKeyState: UInt32 = 0
        var utf16 = [UniChar](repeating: 0, count: 8)
        var length = 0
        let status = UCKeyTranslate(
            layout,
            code,
            UInt16(kUCKeyActionDisplay),
            0,
            keyboardType,
            OptionBits(kUCKeyTranslateNoDeadKeysBit),
            &deadKeyState,
            utf16.count,
            &length,
            &utf16
        )
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: utf16, count: length)
    }

    // MARK: - 剪贴板快照 / 恢复

    /// 把剪贴板上所有条目、所有类型原样抄下来。
    /// 只存字符串是不够的——用户剪贴板里可能是一张图、一段 RTF、一堆文件。
    private func snapshotItems(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            var captured: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { captured[type] = data }
            }
            return captured
        }
    }

    private func restore(_ pasteboard: NSPasteboard, _ snapshot: [[NSPasteboard.PasteboardType: Data]]) {
        pasteboard.clearContents()
        let items = snapshot.map { captured -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in captured { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }
}
