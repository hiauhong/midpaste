#!/bin/bash
# 把 midpaste 打包成 MidPaste.app。
#
# 为什么必须有 bundle（本机实测，2026-09-21）：
#
#   启动方式            能成为 active app？   辅助功能权限
#   ────────────────────────────────────────────────────────
#   裸二进制（shell）   ❌ isActive=false     ✅ 从父进程继承
#   .app（经 open）     ✅ isActive=true      ❌ 要自己的一份
#
# 这个进程需要 key window（`midpaste verify` 要验证「粘贴进聚焦输入框」），
# 而**只有 active app 的窗口能成为 key window**。裸二进制永远激活不了自己，
# 所以必须走 bundle + LaunchServices。代价是 TCC 会把权限算在 bundle 头上，
# 首次运行需要你在「系统设置 → 隐私与安全性 → 辅助功能」里给它勾一次。
#
# 这一步有两个坑：
#   1. 替换正在运行的 bundle 会让 TCC **静默撤销**授权（磁盘上的签名不再匹配进程），
#      安装前先退出正在运行的实例。
#   2. 长期使用需要固定的签名证书，临时签名在重新构建后可能需要再次授权。
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/MidPaste.app
BIN=midpaste

echo "▸ 构建 release…"
swift build -c release --product "$BIN"

# 安装到固定路径前，请先退出运行中的实例。
if pgrep -fx "$PWD/$APP/Contents/MacOS/$BIN" >/dev/null; then
  echo "请先退出当前构建目录中的 MidPaste。" >&2
  exit 1
fi

echo "▸ 组装 $APP …"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp ".build/release/$BIN" "$APP/Contents/MacOS/$BIN"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp assets/appicon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# 图标资产必须一起打包，而且必须**平铺**进 Contents/Resources。
#
# 为什么平铺：IconLoader.locate / IconPicker.svgURL 把 Bundle.main.resourceURL 排在
# 查找顺序第一位，并且**直接拼 "<名字>.svg"**（对仓内路径才拼 "assets/menubar"）。
# 所以资源得落在 Contents/Resources/m-wide.svg，而不是 Contents/Resources/menubar/。
#
# 为什么必须有：locate 的「从可执行文件往上 5 级」兜底只在 .app 还躺在仓目录里时
# 才够得着 assets/menubar。一旦挪到 /Applications，或以后由 launchd 从别处拉起，
# 所有根都落空 → locate 返回 nil → 菜单栏空白。而 IconLoader 的注释写得很清楚：
# 一个看不见的菜单栏图标比一个丑的糟糕得多（用户会以为程序没跑起来）。
cp assets/menubar/*.svg "$APP/Contents/Resources/"
echo "  · 图标 $(ls "$APP/Contents/Resources"/*.svg | wc -l | tr -d ' ') 个 → Contents/Resources/*.svg"

# 私有构建默认读取固定身份，独立构建可用 CODESIGN_IDENTITY 指定本地证书。
DEFAULT_IDENTITY="-"
identity_file="scripts/signing-identity.txt"
if [[ -f "$identity_file" ]]; then
  DEFAULT_IDENTITY="$(cat "$identity_file")"
fi
SIGN_IDENTITY="${CODESIGN_IDENTITY:-$DEFAULT_IDENTITY}"
if [ -n "$SIGN_IDENTITY" ] && [ "$SIGN_IDENTITY" != "-" ] \
   && ! security find-identity -v -p codesigning 2>/dev/null | grep -qi "$SIGN_IDENTITY"; then
  echo "⚠️  钥匙串里找不到签名身份 $SIGN_IDENTITY" >&2
  echo "    退回 ad-hoc：每次重新打包都会让辅助功能授权失效" >&2
  SIGN_IDENTITY="-"
fi

if [ "$SIGN_IDENTITY" = "-" ]; then
  codesign --force --sign - --timestamp=none "$APP"
else
  codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP"
fi

echo "▸ 完成：$APP"
echo "  身份 = $SIGN_IDENTITY"
echo "  cdhash = $(codesign -dv --verbose=4 "$APP" 2>&1 | awk -F= '/^CDHash/{print $2}')"
echo
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "⚠️  ad-hoc 签名：重新打包会改变 cdhash，而 TCC 的辅助功能授权是按 cdhash 记的"
  echo "    —— 所以**每次重新打包都会让已经授过的权失效**。症状很迷惑：系统设置里"
  echo "    MidPaste 明明是打开的，程序却仍然报未授权。"
  echo "    处置：在列表里选中 MidPaste 按减号删掉，再跑一次 verify 重新授权；"
  echo "    然后**不要再重新打包**（要改代码就先改完、再打包、再授权，别反过来）。"
  echo "    治本：CODESIGN_IDENTITY=\"你的代码签名证书\" ./scripts/build-app.sh"
  echo
  echo "⚠️  第二条（2026-10-16 实测）：launchd 缓存着**旧包**的代码签名约束，重打包后直接"
  echo "    kickstart 会**闪退**——DiagnosticReports 里是 SIGKILL / Launch Constraint Violation，"
  echo "    而 codesign --verify 明明报 valid。处置：重新注册这份 LaunchAgent，逼 launchd 重读签名："
  echo "      launchctl bootout   gui/\$(id -u)/com.hiauhong.midpaste"
  echo "      launchctl bootstrap gui/\$(id -u) ~/Library/LaunchAgents/com.hiauhong.midpaste.plist"
  echo "    （kickstart -k 有时能起来、有时不能——重启两次再看进程在不在。）"
else
  echo "✅ 用证书签名：DR 跟证书走，重打包不会改变它 —— 辅助功能授权不用再重授，"
  echo "   launchd 那条「缓存旧签名 → 闪退」也不会再出现。"
  echo "   （只有**换签名身份**那一次要重新授权；同一个身份下重打包不用。）"
fi
echo
echo "用法："
echo "  open -W $APP --args verify --report /tmp/midpaste-verify.txt   # 端到端验证"
echo "  open -W $APP --args run --verbose                             # 跑产品"
echo
echo "提示：产品 midpaste run 其实**不需要 bundle** —— 它贴进的是你当前聚焦的 app，"
echo "      用的是终端那份已授权的身份。想省掉这整套 TCC 折腾就直接跑裸二进制。"
