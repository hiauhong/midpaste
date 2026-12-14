import Darwin
import Foundation
import MidPasteCore

/// 单实例锁：**同一时刻只允许一个 midpaste 占用事件流。**
///
/// ## 为什么需要
///
/// 两个 `midpaste run` 会各装一个 session event tap，中键那一下**两个都会贴**——
/// 用户看到的是同一段字被粘两遍。而 `run` 在跑时再跑 `verify` 更隐蔽：verify 为了验
/// 「中键全链路」合成的那一下，会先被产品那个 tap 吃掉/处理掉，于是它报出来的是
/// 「两个实例互相干扰」的结果，而不是真实链路的结果。**一个会说谎的验证器比没有更糟。**
///
/// 所以互斥的单位是「谁在占事件流」，而不是「谁叫 midpaste」：`run` 与 `verify` 共用
/// 同一把锁。（探针 `midpaste-probe watch` 也装 tap，但它是独立的诊断工具，不参与产品互斥。）
///
/// ## 为什么是 flock，而不是「看见锁文件就算在跑」
///
/// `flock` 由**内核**在进程死亡时释放：崩溃、`kill -9`、断电都不会留下一个挡住下次
/// 启动的僵尸锁。换成「文件存在即有人在跑」就必然要自己处理「文件还在、进程早没了」，
/// 而那个判断永远有竞态（pid 还会被复用）。
///
/// 所以判据永远是 `flock` 本身。文件里写的 pid/模式/启动时间**只用于给人看**
/// （告诉用户是谁在跑、怎么跟它说话），读不出来也不影响判断。
///
/// ## 为什么不违反「不落盘」
///
/// 这个文件里只有 pid、模式和启动时间——**没有任何一个字符来自你的选区**，
/// 和 `ax-profiles.json` 是同一类东西：本机运行元数据，不是用户内容。
/// 缓冲区仍然只在内存里、退出即清。
final class SingleInstance {
    enum Acquisition {
        /// 拿到锁（或本进程已经拿着）。
        case acquired
        /// 有别的实例在跑，附上它留在锁文件里的自述。
        case busy(InstanceLockRecord)
        /// 锁机制本身用不了（state 目录写不了之类）。**不等于**有别的实例在跑。
        case unavailable(String)
    }

    /// 和 `ax-profiles.json` 同目录（本机运行元数据一律放 `~/.local/state/`）。
    static var lockURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/midpaste", isDirectory: true)
            .appendingPathComponent("midpaste.lock")
    }

    /// 进程级持有：取到的锁存这里，**永不主动释放**。
    ///
    /// fd 故意不关、也不写 `deinit`——「锁活到进程结束」就不依赖 ARC 的时机。
    /// 靠 `deinit` 释放的话，一次提前释放就会**静默**把锁丢掉（锁没生效，谁都看不出来），
    /// 而那正是最难查的一类 bug。代价是一个 fd 用到进程退出，这是锁文件的常规做法。
    private static var held: SingleInstance?

    let mode: String
    private let fd: Int32

    private init(mode: String, fd: Int32) {
        self.mode = mode
        self.fd = fd
    }

    // MARK: - 取锁

    static func acquire(mode: String) -> Acquisition {
        // 同一进程内重复取：直接复用。flock 是按「打开的文件描述」记的，第二次 open
        // 会拿到另一个描述从而被自己挡住——那对同一进程来说是纯粹的自我干扰。
        if held != nil { return .acquired }

        let url = lockURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )

        // O_CLOEXEC：锁不该被 exec 出去的子孙继承（verify 会 spawn `/usr/bin/open`）。
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            return .unavailable("打不开 \(url.path)（errno \(errno)）")
        }

        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            // EWOULDBLOCK = 有人正拿着。别的 errno 是环境问题，不能混为一谈：
            // 报成「有实例在跑」会让用户去找一个根本不存在的进程。
            return code == EWOULDBLOCK
                ? .busy(readRecord())
                : .unavailable("flock 失败（errno \(code)）")
        }

        let holder = SingleInstance(mode: mode, fd: fd)
        holder.writeRecord()
        held = holder
        return .acquired
    }

    /// 调用方用的一步到位版本：可以继续 → `true`；已有实例在跑 → 打印说明并 `false`。
    ///
    /// 锁机制不可用时**放行**并说明：一个写不了 state 目录的环境不该让工具直接不能用，
    /// 但也不能装作限制生效了——所以是「警告 + 继续」，不是「静默通过」。
    static func acquireOrRefuse(mode: String) -> Bool {
        switch acquire(mode: mode) {
        case .acquired:
            return true
        case .busy(let occupant):
            print(refusalText(occupant: occupant, attempted: mode))
            return false
        case .unavailable(let why):
            print("""

            ⚠️ 单实例锁不可用（\(why)）。
               本次**不设**单实例限制——如果同时还有别的实例在跑，中键可能会贴两次。
            """)
            return true
        }
    }

    // MARK: - 锁文件的自述（只给人看）

    private func writeRecord() {
        let text = InstanceLockRecord(pid: getpid(), mode: mode, started: Date()).rendered()
        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        text.withCString { pointer in
            _ = write(fd, pointer, strlen(pointer))
        }
    }

    private static func readRecord() -> InstanceLockRecord {
        guard let text = try? String(contentsOf: lockURL, encoding: .utf8) else {
            return InstanceLockRecord()
        }
        return InstanceLockRecord.parse(text)
    }

    static func refusalText(occupant: InstanceLockRecord, attempted: String) -> String {
        var who = "（锁文件里没有可用的自述，只知道有人在跑）"
        if let pid = occupant.pid {
            var parts = ["pid \(pid)"]
            if let mode = occupant.mode { parts.append(mode) }
            if let started = occupant.started {
                parts.append("启动于 \(displayFormatter.string(from: started))")
            }
            // 锁是持有者进程活着才成立的（flock 随进程死亡释放），所以这里查不到活体
            // 基本只会是「它正在退出、锁还没换手」那一瞬间。
            if kill(pid, 0) != 0 { parts.append("（该进程已经不在了，锁正在换手——稍等重试）") }
            who = parts.joined(separator: "，")
        }

        let target = occupant.pid.map(String.init) ?? "<上面的 pid>"
        return """

        ❌ 已经有一个 MidPaste 在占用事件流，本次（\(attempted)）不再启动。

           正在跑的是：\(who)
           锁文件：\(lockURL.path)

           为什么只允许一个：两个实例各装一个事件 tap，中键那一下会**各贴一次**；
           而 verify 合成的中键会先被在跑的那个 tap 吃掉，验出来的就不是真实链路了。

           怎么处理：
             kill -USR1 \(target)     # 只想看看它的缓冲区状态（不会杀它）
             kill \(target)           # 让它正常退出，然后重跑
        """
    }

    /// 只用于把「启动时间」写成人看得懂的样子。
    ///
    /// `en_US_POSIX` 不是崇洋：`DateFormatter` 只设 `dateFormat` 时，最终格式仍会被
    /// 用户的区域/24 小时制偏好改写（实测设了 `HH:mm:ss` 却打出「上午11:14:39」）。
    /// 锁死 locale 才能让 `HH:mm:ss` 真的是 24 小时制，换台机器也长一样。
    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
