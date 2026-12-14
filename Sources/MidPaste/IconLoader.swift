import AppKit
import Foundation

/// 菜单栏图标的加载。
///
/// 图标是 **template image**：macOS 只取它的 alpha，颜色由系统按浅色/深色菜单栏
/// 自己决定。所以线框风格不只是审美选择，它正是这种图标该有的画法——SVG 里的
/// 颜色（黑）会被完全忽略，只有「哪里不透明」有意义。
///
/// 唯一真相源是 `assets/menubar/*.svg`：改图标只改那个文件，不重新编译也能生效
/// （路径是运行时找的）。**不把 SVG 嵌进二进制**——那会变成两份真相。
enum IconLoader {
    /// 默认图标。会被配置里的 `menuBarIcon` 覆盖。
    ///
    /// 选它的过程（都是渲染出来看的，不是想的）：18px 是线框图标的判据尺寸，
    /// 一轮轮淘汰下来只有字母能活——
    ///
    /// | 候选 | 144px | 18px |
    /// |---|---|---|
    /// | 鼠标 + 滚轮/横杠/箭头 | 都可以 | 细节糊掉、或和轮廓粘在一起 |
    /// | 汉字「中」 | 清楚 | 四笔在小尺寸必然密，糊 |
    /// | 圆 + 实心点 | 干净 | 清楚但像「录制」按钮 |
    /// | 两块错位方块 | 干净 | 两个轮廓糊成一坨 |
    /// | **字母 M** | 干净 | **依然可读** ← 唯一活下来的 |
    static let fallbackName = "m-wide"

    /// 实际用哪个名字：配置优先。
    ///
    /// 读配置而不是写死常量，是为了**换图标不用重新编译**——图标是运行时按名字找
    /// SVG 加载的（见 `locate`），所以改配置 + 重启进程就生效，你可以自己试。
    static var chosenName: String {
        Config.load().menuBarIcon ?? fallbackName
    }

    /// 按顺序找：bundle 资源 → 可执行文件往上几级 → 当前目录。
    /// 裸 CLI 与打包成 app 两种跑法都要能找到，所以不能只认一个位置。
    private static func locate(_ name: String) -> URL? {
        let fm = FileManager.default
        var roots: [URL] = []
        if let res = Bundle.main.resourceURL { roots.append(res) }

        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            .deletingLastPathComponent()
        for _ in 0..<5 {
            roots.append(dir.appendingPathComponent("assets/menubar"))
            roots.append(dir.appendingPathComponent("Resources"))
            dir = dir.deletingLastPathComponent()
        }
        roots.append(URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("assets/menubar"))

        return roots
            .map { $0.appendingPathComponent("\(name).svg") }
            .first { fm.fileExists(atPath: $0.path) }
    }

    /// 菜单栏图标。加载不到时返回 nil，调用方应退回文字标题——
    /// **一个看不见的菜单栏图标比一个丑的糟糕得多**（用户会以为程序没跑起来）。
    static func menuBarIcon() -> NSImage? {
        guard let url = locate(chosenName), let image = NSImage(contentsOf: url) else {
            // 配置写错了名字也别让菜单栏空着——退回默认图标
            guard chosenName != fallbackName,
                  let fallback = locate(fallbackName),
                  let image = NSImage(contentsOf: fallback) else { return nil }
            Log.shared.log("菜单栏图标 \(chosenName) 找不到，已退回 \(fallbackName)")
            image.isTemplate = true
            image.size = NSSize(width: 18, height: 18)
            return image
        }
        image.isTemplate = true
        // 菜单栏按 18pt 高渲染；SVG 的 viewBox 就是 18×18，所以 1:1
        image.size = NSSize(width: 18, height: 18)
        return image
    }

    /// 手上所有候选图标（对比图就是拿它们渲染的）。想换就把名字填进配置的
    /// `menuBarIcon`，重启进程即可。
    static let allCandidates = [
        // 字母派
        "m-wide", "monogram-m", "m-thin",
        // 鼠标派
        "mouse-wheel-pill", "mouse-wheel", "mouse-bar", "mouse-arrow",
        "mouse-press", "mouse-middle",
        // 抽象派
        "target-thin", "target", "zhong-thin", "zhong",
        "capsule-line", "offset-squares", "buffer-knockout", "buffer-pair",
    ]
}
