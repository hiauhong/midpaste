import AppKit
import Foundation

/// 在**真实菜单栏里**挑图标。
///
/// 为什么要这个：拿一张白底 PNG 让人挑图标是错的——那和它在你菜单栏里、压在你
/// 那张壁纸上的样子完全是两回事（template image 的颜色由系统按壁纸明暗决定，
/// 尺寸也是真实渲染尺寸）。所以我一开始自己挑了一个直接换上，是很糟糕的做法：
/// 图标是用户自己的审美，不该由我拍板。
///
/// 做法：把候选**同时**摆进菜单栏，各自带一个菜单，点哪个就用哪个。
final class IconPicker {
    private var items: [NSStatusItem] = []
    private let names: [String]

    init(names: [String]) {
        self.names = names
    }

    func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        print("候选图标已摆进菜单栏（从左到右）：")
        for (i, name) in names.enumerated() {
            print("  \(i + 1). \(name)")
        }
        print("")
        print("看菜单栏挑一个，点它 → 「用这个」。会写进配置并退出。")
        print("也可以直接 Ctrl+C，什么都不改。")

        var usable: [NSStatusItem] = []
        for name in names {
            guard let url = Self.svgURL(name), let image = NSImage(contentsOf: url) else {
                print("  ⚠️ \(name) 加载不了，跳过")
                continue
            }
            image.isTemplate = true
            image.size = NSSize(width: 18, height: 18)

            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.button?.image = image
            item.button?.imagePosition = .imageOnly
            item.button?.toolTip = name

            let menu = NSMenu()
            let choose = NSMenuItem(
                title: "用这个：\(name)", action: #selector(choose(_:)), keyEquivalent: ""
            )
            choose.target = self
            choose.representedObject = name
            menu.addItem(choose)
            item.menu = menu

            items.append(item)
            usable.append(item)
        }

        guard !usable.isEmpty else {
            print("❌ 一个候选都加载不了")
            exit(1)
        }
        app.run()
        exit(0)
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        var config = Config.load()
        config.menuBarIcon = name
        config.save()
        print("")
        print("✅ 已选 \(name)，写进了 \(Config.defaultURL().path)")
        print("   重启 midpaste 生效：pkill -f 'midpaste run' 然后重新启动它")
        exit(0)
    }

    /// 和 `IconLoader.locate` 同一套找法（两边都得在裸 CLI 与 app bundle 下都能找到）。
    static func svgURL(_ name: String) -> URL? {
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
        roots.append(URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("assets/menubar"))
        return roots
            .map { $0.appendingPathComponent("\(name).svg") }
            .first { fm.fileExists(atPath: $0.path) }
    }
}
