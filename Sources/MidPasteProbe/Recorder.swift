import Foundation
import MidPasteCore

/// NDJSON 记录器。一行一条采样，方便直接 `jq` 或者 `report` 聚合。
///
/// **永不写入选中的内容**——选区可能是密码、密钥、私信。只记长度和判读结果。
final class NDJSONRecorder {
    let url: URL
    private var handle: FileHandle?
    private let iso = ISO8601DateFormatter()

    init(url: URL) {
        self.url = url
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
    }

    /// 默认落点：`~/.local/state/midpaste/probe-<时间戳>.jsonl`
    /// （放状态目录、放仓外；内容不含选区字符）
    static func defaultURL() -> URL {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withYear, .withMonth, .withDay, .withTime, .withColonSeparatorInTime]
        let safe = stamp.string(from: Date())
            .replacingOccurrences(of: ":", with: "")
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/midpaste", isDirectory: true)
        return base.appendingPathComponent("probe-\(safe).jsonl")
    }

    func write(_ fields: [String: Any]) {
        guard let handle,
              JSONSerialization.isValidJSONObject(fields),
              let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        else { return }
        handle.write(data)
        handle.write(Data([0x0A]))
    }

    func makeFields(from snap: AXProbe.Snapshot, outcome: String) -> [String: Any] {
        var f: [String: Any] = [
            "ts": iso.string(from: Date()),
            "trigger": snap.trigger,
            "selectedReadable": snap.selectedReadable,
            "selectedLen": snap.selectedLength,
            "selectedSettable": snap.selectedSettable,
            "valueReadable": snap.valueReadable,
            "latencyMS": (snap.latencyMS * 100).rounded() / 100,
            "outcome": outcome,
        ]
        if let bundleID = snap.bundleID { f["bundleID"] = bundleID }
        if let appName = snap.appName { f["app"] = appName }
        if let role = snap.role { f["role"] = role }
        if let cursorRole = snap.cursorRole { f["cursorRole"] = cursorRole }
        if let focusError = snap.focusError { f["focusError"] = focusError.rawValue }
        if let range = snap.rangeBefore {
            f["rangeBefore"] = ["loc": range.location, "len": range.length]
        }
        if let verdict = snap.writeVerdict { f["writeVerdict"] = verdict.label }
        return f
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}
