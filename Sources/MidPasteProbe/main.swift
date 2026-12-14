import Foundation
import MidPasteCore

// M0 覆盖率探针——一次性的量具，量完就该丢。
//
// 它存在的唯一理由：MidPaste 真正的风险不是代码量，是 **AX 的覆盖率**。
// 在花钱写产品之前，先用一天量出这四个数：
//   ① AX 在每个 app 里读得到选中吗（决定自动捕获能不能当主路径）
//   ② AX 写回去有多少是「假成功」（决定上屏的两级怎么排序）
//   ③ 光标 role 到底长什么样（决定中键门禁只能否决、不能允许）
//   ④ 单事件能带多少字符、长文本上屏多快（决定分块策略）
//
// 记录里**永不写入选中的内容**——只记长度与判读结果。

let usage = """
MidPaste · M0 覆盖率探针

用法:
  midpaste-probe doctor [--prompt]      权限与环境自检（--prompt 弹系统授权引导）
  midpaste-probe selftest [--post-test --into <bundleID>]
                                        量单事件容量与分块基准（默不上屏）
  midpaste-probe delivery [--limits 8,20,64,128,512,2048,8192]
                                        投递实测：在**自己进程内**建文本框，
                                        把合成事件打进去读回来（不碰任何用户 app）
        --focused         走真窗口 post（需要前台焦点；锁屏时不可用）
  midpaste-probe watch [选项]           挂 tap；逐个 app 选字，记录 AX 覆盖情况
        --write-test      额外做原地写回测试（内容一个字符都不改，只看选区范围）
        --debounce MS     去抖窗口，默认 200
        --out PATH        NDJSON 落点
  midpaste-probe report [--in PATH]     把 NDJSON 聚合成覆盖率表

典型流程:
  midpaste-probe doctor                       # 先确认权限
  midpaste-probe selftest                     # 量「存得下」
  midpaste-probe delivery                     # 量「送得到」（关键的另一半）
  midpaste-probe watch                        # 开着它去日常 app 里选字
  midpaste-probe report                       # 出一张表，据此定 M1
"""

let argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first else {
    print(usage)
    exit(2)
}
let rest = Array(argv.dropFirst())

func hasFlag(_ name: String) -> Bool { rest.contains(name) }
func option(_ name: String) -> String? {
    guard let i = rest.firstIndex(of: name), i + 1 < rest.count else { return nil }
    return rest[i + 1]
}

switch command {
case "doctor":
    if hasFlag("--prompt") {
        let granted = AXProbe.promptForTrust()
        print(granted ? "已授权。" : "仍未授权——请在系统设置里勾上你的终端 app，然后重跑。")
        print()
    }
    Doctor.run()

case "selftest":
    SelfTest.run(into: option("--into"), postTest: hasFlag("--post-test"))

case "delivery":
    let limits = option("--limits")?
        .split(separator: ",")
        .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    _ = DeliveryTest.run(limits: (limits?.isEmpty ?? true) ? nil : limits, focused: hasFlag("--focused"))

case "watch":
    let debounceMS = option("--debounce").flatMap(Double.init) ?? 200
    let recorder: NDJSONRecorder
    if let path = option("--out") {
        recorder = NDJSONRecorder(url: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
    } else {
        recorder = NDJSONRecorder(url: NDJSONRecorder.defaultURL())
    }
    Watcher(debounce: debounceMS / 1000, writeTest: hasFlag("--write-test"), recorder: recorder).run()

case "report":
    Report.run(input: option("--in"))

case "-h", "--help", "help":
    print(usage)

default:
    print("未知子命令: \(command)\n")
    print(usage)
    exit(2)
}
