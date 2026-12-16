# MidPaste

[![Vibe coded](https://img.shields.io/badge/vibe-coded-%23ff69b4?style=flat-square)](https://en.wikipedia.org/wiki/Vibe_coding)

在 Mac 上选中一段文字，再按鼠标中键或四指轻点触控板，即可把文字插入当前输入框。

## 怎么用

1. 按下方步骤构建并启动 MidPaste。在「系统设置 → 隐私与安全性 → 辅助功能」中授权。
2. 用鼠标划选文字或双击选词。菜单栏图标可以查看最近的选区。
3. 把光标放在目标输入框，按鼠标中键或四指轻点触控板。

## 与普通复制粘贴的区别

- 最近选区保存在内存中，退出应用即清空。平时可以继续用 ⌘C 和 ⌘V 操作系统剪贴板。
- 默认通过辅助功能读取选区。部分应用读不到选区时会临时借用系统复制，并在条件允许时恢复剪贴板。
- 粘贴时直接发送文字。浏览器中的链接和标签页仍可响应中键。

## 已知限制

- **浏览器里的链接不算粘贴。** 中键落在链接、封面或标签页上时，它不粘贴，但会把这一下
  原样交给浏览器——点链接该开新标签页就开，点标签页该关就关。不会被塞进一段字。
- **四指轻点可能随系统升级失效。** 它依赖一个系统私有接口；失效时中键照常可用，
  日志里会记录，触点帧恢复后自动拨回。
- **还没有上架 Mac App Store。** 可通过 GitHub Releases 的 macOS 包安装；没有发布包时按下面从源码构建。
- **键盘选区暂时读不到。** 用鼠标划选或双击选词没问题；用 Shift + 方向键选中的文字
  还读不到。

## 安装

需要 macOS 14+ 和 Xcode Command Line Tools。

```sh
git clone https://github.com/hiauhong/midpaste.git
cd midpaste
./scripts/build-app.sh
open build/MidPaste.app
```

首次使用前请将应用移到固定位置。长期使用建议通过 `CODESIGN_IDENTITY` 指定自己的代码签名证书，临时签名在重新构建后可能需要再次授权。

## 自动更新

macOS 版内置 [Sparkle](https://sparkle-project.org) 自动更新：每天在后台检查一次 GitHub Release，有新版时弹窗，确认后下载、校验 EdDSA 签名、替换并重启；配置和辅助功能授权都留在原处。菜单栏里的「检查更新…」可以立刻检查。首次装到带更新通道的版本需要手动下载一次，之后就能自动更新。

首次构建会由 SwiftPM 下载 Sparkle（约 10 MB），需要联网。Sparkle 以 MIT 发布，许可见 [assets/Sparkle-LICENSE.txt](assets/Sparkle-LICENSE.txt)。

## 给开发者

```sh
swift test                        # 纯逻辑 + 契约扫描，不需要权限
./.build/debug/midpaste selfcheck # 进程内验证分块上屏
./.build/debug/midpaste verify    # 端到端验证（需要已授权的 app bundle）
```

## 许可

MIT，见 [LICENSE](LICENSE)。
