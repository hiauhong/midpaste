import Foundation
import MidPasteCore

/// AX 观察记录的落盘——也就是那份**自动维护的白名单**。
///
/// ## 为什么它不违反「不落盘」
///
/// 项目有一条硬规矩：缓冲区只在内存里、退出即清。但那条规矩保护的是**用户选中的内容**。
/// 这里存的是 `bundle id + 几个计数`——没有任何一个字符来自你的选区。所以它是安全的，
/// 而且**必须**落盘才有意义：一份每次重启就忘光的名单等于没有名单，
/// 用户每次开机后都要重新等那段观察期、并且白跑几次兜底。
///
/// 出问题就当作没有（返回空表）——观察记录丢了只是「重新学一遍」，不该影响启动。
final class AXProfileStore {
    private let url: URL

    init(url: URL? = nil) {
        self.url = url ?? FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/midpaste", isDirectory: true)
            .appendingPathComponent("ax-profiles.json")
    }

    func load() -> [String: AXRetryPolicy.Profile] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: AXRetryPolicy.Profile].self, from: data)) ?? [:]
    }

    func save(_ profiles: [String: AXRetryPolicy.Profile]) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }
}
