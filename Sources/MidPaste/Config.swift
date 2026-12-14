import Foundation
import MidPasteCore

/// 落盘的配置。就一个文件、就几项，不搞设置界面。
///
/// 位置：`~/.local/state/midpaste/config.json`
///
/// ```json
/// {
///   "menuBarIcon": "pages-big",
///   "noClipboardFallbackFor": ["com.tencent.xinWeChat"],
///   "preferClipboardFor": ["com.electron.lark"]
/// }
/// ```
///
/// **内容**在 `MidPasteCore.ConfigPayload`（那里有全部的字段说明）。这个类型只负责
/// 三件事：路径、读写、以及「读不出来就当作空配置」这条策略——
/// **配置坏了不该影响启动，最坏情况就是回到默认行为**。
///
/// 至于「解码容错」为什么必须放在 Core 里手写、为什么不能靠编译器合成的
/// `Decodable`，见 `ConfigPayload` 的类型注释：那个坑让用户的图标静默退回兜底值，
/// 而界面上一个字都没有。
struct Config {
    var payload = ConfigPayload()

    // 转发一层，调用点（Engine / IconLoader / IconPicker / main）不用改。

    var noClipboardFallbackFor: [String] { payload.noClipboardFallbackFor }
    var preferClipboardFor: [String] { payload.preferClipboardFor }

    var menuBarIcon: String? {
        get { payload.menuBarIcon }
        set { payload.menuBarIcon = newValue }
    }

    /// 只存 bundle id 与图标名，不存任何用户内容。
    static func defaultURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/midpaste", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    static func load(from url: URL? = nil) -> Config {
        let target = url ?? defaultURL()
        // 没有文件是常态（第一次跑），不吭声。
        guard let data = try? Data(contentsOf: target) else { return Config() }
        do {
            return Config(payload: try JSONDecoder().decode(ConfigPayload.self, from: data))
        } catch {
            // 文件在那儿却读不懂 —— 这是**静默失效的温床**：图标名、⌘C 豁免名单会一起
            // 悄悄回到默认值，界面上一句提示都没有（2026-10-12 就是这么丢掉图标的）。
            // 所以这里必须留一行，让「为什么我的设置没了」有据可查。
            Log.shared.log("配置文件读不出来（\(target.path)），本次按默认值启动：\(error)")
            return Config()
        }
    }

    /// 写回磁盘。只被 `icon-picker` 用来记住你选中的图标。
    func save(to url: URL? = nil) {
        let target = url ?? Self.defaultURL()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload) else { return }
        try? FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: target, options: .atomic)
    }

    func allowsClipboardFallback(for bundleID: String?) -> Bool {
        payload.allowsClipboardFallback(for: bundleID)
    }

    func prefersClipboardFallback(for bundleID: String?) -> Bool {
        payload.prefersClipboardFallback(for: bundleID)
    }
}
