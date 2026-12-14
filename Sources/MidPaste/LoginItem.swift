import Foundation

/// 开机自启（LaunchAgent）。
///
/// ## 为什么必须指向 app bundle，不能指向裸二进制（实测）
///
/// 同一个二进制，换个启动方式，辅助功能权限就不一样：
///
/// | 启动方式 | AX 权限 |
/// |---|---|
/// | 终端里直接跑 | ✅ 已授予（算在**终端**头上） |
/// | launchd 拉起 | ❌ **未授予** |
///
/// 因为裸二进制的 TCC 授权归属于**父进程**，而 launchd 拉起时没有那个父身份。
/// 所以自启写裸二进制等于**自启一个瞎的进程**——它跑起来但读不到任何选区。
///
/// 指向 `MidPaste.app/Contents/MacOS/midpaste` 才有自己的 TCC 身份，
/// 代价是要给那个 bundle 授一次辅助功能权限。
///
/// ## 为什么用 LaunchAgent 而不是 `SMAppService`
///
/// `SMAppService.mainApp` 更"正统"、还能出现在「系统设置 → 登录项」里，但它要求
/// 正经签名的 bundle（2026-10 之前是 ad-hoc，那会儿根本进不去）。现在虽然换成了
/// 自签证书，这套 LaunchAgent 已经跑通、行为可预测，没有非换不可的理由。
/// 代价是它不出现在登录项 UI 里，所以我们自己做菜单项来管它。
enum LoginItem {
    static let label = "com.hiauhong.midpaste"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// 不能开启的原因；能开启则为 nil。给菜单用——**宁可把原因写在菜单上，
    /// 也不要让用户点了一下、自启起来一个瞎的进程。**
    static func blocker() -> String? {
        targetExecutable() == nil
            ? "需先 ./scripts/build-app.sh"
            : nil
    }

    /// 自启应该拉起的可执行文件。
    ///
    /// 优先"自己就在 bundle 里跑"，否则找 `build/MidPaste.app`——
    /// 后者正是"终端里跑裸 CLI、但想让自启走 bundle"这个常见组合。
    static func targetExecutable() -> URL? {
        let fm = FileManager.default

        // 已经在 bundle 里
        if Bundle.main.bundleIdentifier != nil,
           Bundle.main.bundlePath.hasSuffix(".app"),
           let exe = Bundle.main.executableURL {
            return exe
        }

        // 从可执行文件往上找 build/MidPaste.app
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            .deletingLastPathComponent()
        for _ in 0..<5 {
            let exe = dir.appendingPathComponent("build/MidPaste.app/Contents/MacOS/midpaste")
            if fm.isExecutableFile(atPath: exe.path) { return exe }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    static var targetDescription: String {
        guard let exe = targetExecutable() else { return "（还没有 app bundle）" }
        return exe.path.contains("build/MidPaste.app") ? "build/MidPaste.app" : "当前 app bundle"
    }

    enum Failure: Error, CustomStringConvertible {
        case noTarget
        case writeFailed(String)
        case launchctlFailed(String)

        var description: String {
            switch self {
            case .noTarget: return "找不到可自启的 app bundle"
            case .writeFailed(let s): return "写 LaunchAgent 失败：\(s)"
            case .launchctlFailed(let s): return "launchctl 失败：\(s)"
            }
        }
    }

    static func enable() throws {
        guard let exe = targetExecutable() else { throw Failure.noTarget }

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>\(label)</string>
          <key>ProgramArguments</key>
          <array>
            <string>\(exe.path)</string>
            <string>run</string>
            <string>--menubar</string>
          </array>
          <key>RunAtLoad</key><true/>
          <!--
            刻意**不加** KeepAlive。曾经想用 SuccessfulExit=false 只重启崩溃的情况，
            但那是危险组合：没有辅助功能权限时进程会 exit(1)（不是崩溃），
            launchd 会把它当成异常退出 → **无限重启**。
            菜单栏 app 崩了用户一眼就看得出来（图标没了），自己再起一下就行，
            比换来一个重启风暴划算。
          -->
          <!-- 只在图形会话里跑：菜单栏图标需要有 Aqua 会话 -->
          <key>LimitLoadToSessionType</key><string>Aqua</string>
          <key>StandardOutPath</key><string>\(logPath)</string>
          <key>StandardErrorPath</key><string>\(logPath)</string>
        </dict></plist>
        """

        do {
            try FileManager.default.createDirectory(
                at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try plist.write(to: plistURL, atomically: true, encoding: .utf8)
        } catch {
            throw Failure.writeFailed(error.localizedDescription)
        }

        // 已经加载过就先卸掉，否则 bootstrap 会报 "already bootstrapped"
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        if let err = launchctl(["bootstrap", "gui/\(getuid())", plistURL.path]) {
            throw Failure.launchctlFailed(err)
        }
    }

    static func disable() {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
    }

    static var logPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/midpaste/login.log").path
    }

    /// 跑一次 launchctl。返回 nil 表示成功，否则是错误输出。
    @discardableResult
    private static func launchctl(_ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            return error.localizedDescription
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "退出码 \(process.terminationStatus)"
    }
}
