// swift-tools-version: 6.0
import PackageDescription

// 分层照同类工具验证过的结构，外加一层共享的平台原语：
//
//   MidPasteCore  —— 纯逻辑，**不 import AppKit / ApplicationServices / CoreGraphics**。
//                    所以能脱离 app、脱离权限、脱离 GUI 跑测试。
//   MidPasteAX    —— 辅助功能（AX）原语。探针和产品共用，避免同一段 AX 读取写两遍。
//   MidPaste      —— M1 起的产品：引擎 + CLI 运行器。
//   midpaste-probe—— M0 覆盖率探针（一次性量具，量完就该丢）。
//
// swiftLanguageMode(.v5)：事件 tap 回调 + 全局状态在 Swift 6 严格并发下会
// 变成一堆无意义的报错。
let package = Package(
    name: "MidPaste",
    platforms: [.macOS(.v14)],
    dependencies: [
        // 自动更新用 Sparkle；锁精确版本，避免构建时被 2.x 新版本悄悄改行为。
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
        .target(
            name: "MidPasteCore",
            path: "Sources/MidPasteCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "MidPasteAX",
            dependencies: ["MidPasteCore"],
            path: "Sources/MidPasteAX",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "midpaste",
            dependencies: [
                "MidPasteCore", "MidPasteAX",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/MidPaste",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "midpaste-probe",
            dependencies: ["MidPasteCore", "MidPasteAX"],
            path: "Sources/MidPasteProbe",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MidPasteCoreTests",
            dependencies: ["MidPasteCore"],
            path: "Tests/MidPasteCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
