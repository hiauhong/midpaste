import Foundation

/// 把 `watch` 攒下的 NDJSON 聚合成一张**覆盖率表**。
///
/// 这张表就是 M0 的全部意义：它决定 M1 的形态。
///   · AX 读得到率高 → 自动捕获能当主路径
///   · 读得到率低   → 必须把「显式热键捕获」提到一等公民
///   · 原地写回 applied 率高 → AX 直写可以当真备选
///   · 光标 role 大量是 AXGroup → 印证门禁只能「否决」不能「允许」
enum Report {
    struct Row {
        var label = "—"
        var bundleID = "—"
        var attempts = 0
        var readable = 0
        var nonEmpty = 0
        var appended = 0
        var refreshed = 0
        var ignoredEmpty = 0
        var unreadable = 0
        var settable = 0
        var writeVerdicts: [String: Int] = [:]
        var cursorRoles: [String: Int] = [:]
        var latencies: [Double] = []
    }

    static func run(input: String?) {
        let url: URL
        if let input {
            url = URL(fileURLWithPath: (input as NSString).expandingTildeInPath)
        } else if let latest = latestRecordFile() {
            url = latest
        } else {
            print("找不到记录文件。先跑 `midpaste-probe watch`，或用 `--in <path>` 指定。")
            return
        }

        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            print("读不了 \(url.path)")
            return
        }

        var rows: [String: Row] = [:]
        var total = 0

        for line in raw.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            total += 1
            let bundleID = obj["bundleID"] as? String ?? "—"
            var row = rows[bundleID] ?? Row()
            row.bundleID = bundleID
            row.label = obj["app"] as? String ?? bundleID
            row.attempts += 1

            if obj["selectedReadable"] as? Bool == true { row.readable += 1 }
            if (obj["selectedLen"] as? Int ?? 0) > 0 { row.nonEmpty += 1 }
            if obj["selectedSettable"] as? Bool == true { row.settable += 1 }
            if let ms = obj["latencyMS"] as? Double { row.latencies.append(ms) }
            if let role = obj["cursorRole"] as? String { row.cursorRoles[role, default: 0] += 1 }
            if let verdict = obj["writeVerdict"] as? String { row.writeVerdicts[verdict, default: 0] += 1 }

            switch obj["outcome"] as? String {
            case "appended": row.appended += 1
            case "refreshed": row.refreshed += 1
            case "ignoredEmpty": row.ignoredEmpty += 1
            default: row.unreadable += 1
            }
            rows[bundleID] = row
        }

        guard total > 0 else {
            print("\(url.path) 里没有有效记录。")
            return
        }

        print("MidPaste M0 覆盖率报告")
        print("记录文件: \(url.path)")
        print("样本: \(total) 条")
        print(String(repeating: "─", count: 118))

        print(
            Format.pad("app", 20) + Format.pad("bundleID", 28)
                + Format.padLeft("尝试", 5) + Format.padLeft("读得到", 8) + Format.padLeft("非空", 7)
                + Format.padLeft("入缓冲", 8) + Format.padLeft("空选区", 8) + Format.padLeft("读不到", 8)
                + Format.padLeft("AX可写", 8) + Format.padLeft("p50", 7) + Format.padLeft("p95", 7)
        )
        print(String(repeating: "─", count: 118))

        let sorted = rows.values.sorted { $0.attempts > $1.attempts }
        for row in sorted {
            print(
                Format.pad(String(row.label.prefix(18)), 20)
                    + Format.pad(String(row.bundleID.prefix(26)), 28)
                    + Format.padLeft("\(row.attempts)", 5)
                    + Format.padLeft(Format.pct(row.readable, row.attempts), 8)
                    + Format.padLeft(Format.pct(row.nonEmpty, row.attempts), 7)
                    + Format.padLeft(Format.pct(row.appended, row.attempts), 8)
                    + Format.padLeft(Format.pct(row.ignoredEmpty, row.attempts), 8)
                    + Format.padLeft(Format.pct(row.unreadable, row.attempts), 8)
                    + Format.padLeft(Format.pct(row.settable, row.attempts), 8)
                    + Format.padLeft(Format.ms(percentile(row.latencies, 0.50)), 7)
                    + Format.padLeft(Format.ms(percentile(row.latencies, 0.95)), 7)
            )
        }

        print(String(repeating: "─", count: 118))

        // 光标 role 分布 —— 中键门禁的输入到底长什么样
        print("\n光标 role 分布（中键门禁唯一的位置信号）")
        print(String(repeating: "─", count: 118))
        for row in sorted where !row.cursorRoles.isEmpty {
            let top = row.cursorRoles.sorted { $0.value > $1.value }
                .prefix(6)
                .map { "\($0.key)×\($0.value)" }
                .joined(separator: "  ")
            print(Format.pad(String(row.label.prefix(18)), 20) + top)
        }
        print("  ↑ 大量 AXGroup / AXStaticText / nil 就印证了：命中测试只能用来**否决**，")
        print("    不能用来允许——这正是 PasteDecision 现在的写法。")

        // 原地写回判读
        let allVerdicts = rows.values.reduce(into: [String: Int]()) { acc, row in
            for (k, v) in row.writeVerdicts { acc[k, default: 0] += v }
        }
        if !allVerdicts.isEmpty {
            print("\n原地写回测试（把选中的文字原样写回去，只看选区范围动不动）")
            print(String(repeating: "─", count: 118))
            for (k, v) in allVerdicts.sorted(by: { $0.value > $1.value }) {
                print("  \(Format.pad(k, 16)) \(Format.padLeft("\(v)", 5)) 次")
            }
            if let fake = allVerdicts["fakeSuccess"], fake > 0 {
                print("  ⚠️ 有 \(fake) 次假成功（返回 success 但选区没动）——")
                print("     印证 AX 直写只能当**备用**路径，主路径必须是键盘事件。")
            }
        }

        // 整体结论
        let sum = rows.values.reduce(into: Row()) { acc, row in
            acc.attempts += row.attempts
            acc.readable += row.readable
            acc.nonEmpty += row.nonEmpty
            acc.appended += row.appended
            acc.ignoredEmpty += row.ignoredEmpty
            acc.unreadable += row.unreadable
            acc.settable += row.settable
            acc.latencies += row.latencies
        }
        print("\n整体")
        print(String(repeating: "─", count: 118))
        print("  AX 读得到:   \(Format.pct(sum.readable, sum.attempts))  (\(sum.readable)/\(sum.attempts))")
        print("  真的非空:    \(Format.pct(sum.nonEmpty, sum.attempts))")
        print("  进了缓冲:    \(Format.pct(sum.appended, sum.attempts))")
        print("  读到空选区:  \(Format.pct(sum.ignoredEmpty, sum.attempts))   ← 被 isUsable 正确拒绝")
        print("  完全读不到:  \(Format.pct(sum.unreadable, sum.attempts))   ← 这些 app 只能靠显式热键捕获")
        print("  AX 可写:     \(Format.pct(sum.settable, sum.attempts))")
        print("  延迟:        p50=\(Format.ms(percentile(sum.latencies, 0.5)))ms  "
            + "p95=\(Format.ms(percentile(sum.latencies, 0.95)))ms  "
            + "max=\(Format.ms(sum.latencies.max() ?? 0))ms")
        print("\n  延迟远大于去抖窗口(200ms)的话，说明 AX 查询本身就该离线做，")
        print("  绝不能塞回事件 tap 回调里。")
    }

    private static func latestRecordFile() -> URL? {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/midpaste", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        return names
            .filter { $0.hasPrefix("probe-") && $0.hasSuffix(".jsonl") }
            .sorted()
            .last
            .map { dir.appendingPathComponent($0) }
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }
}
