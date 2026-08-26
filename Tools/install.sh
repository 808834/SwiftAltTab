#!/bin/bash
# 把构建产物安装到 /Applications，供本机所有用户使用。
#
# 为什么安装是独立的一步（而不是让 build.sh 直接写 /Applications）：
# 日常迭代是高频的 `bash build.sh dev`，若每次构建都覆盖全机共享的那一份，
# 其他用户会看到你的半成品版本。`build/` 是构建暂存区，这里才是发布动作。
#
# 用法：bash Tools/install.sh
# 前置：先跑 bash build.sh（正式构建）

set -euo pipefail
cd "$(dirname "$0")/.."

NAME="SwiftAltTab"
SRC="build/$NAME.app"
DEST="/Applications/$NAME.app"

[ -d "$SRC" ] || { echo "✗ 找不到 ${SRC}，请先运行：bash build.sh"; exit 1; }

# 装之前先确认源产物签名是好的，避免把坏的东西推给所有用户
echo "▸ 校验待安装产物…"
codesign --verify "$SRC" || { echo "✗ 源产物签名校验失败，中止安装"; exit 1; }

# 终止**本用户**正在运行的实例。
# 注意两点：
#   1. 匹配 bundle 内的可执行文件路径 —— 用 "SwiftAltTab/build" 之类的模式
#      会漏掉以相对路径 ./build/... 启动的实例，残留旧实例会让 open 只是激活它。
#   2. 必须限定 -u 当前用户 —— 快速用户切换下别的账户可能也在跑这个 app，
#      那些进程既杀不掉（Operation not permitted）也不该由这里去动。
ME="$(id -u)"
if pgrep -u "$ME" -f "$NAME.app/Contents/MacOS/$NAME" >/dev/null 2>&1; then
    echo "▸ 终止当前用户正在运行的实例…"
    pkill -u "$ME" -f "$NAME.app/Contents/MacOS/$NAME" || true
    sleep 1
fi

# 其他用户的实例会继续跑旧版本，直到其注销 —— 明确告知，而不是静默
ALL=$( { pgrep -f "$NAME.app/Contents/MacOS/$NAME" || true; } | wc -l | tr -d " ")
MINE=$( { pgrep -u "$ME" -f "$NAME.app/Contents/MacOS/$NAME" || true; } | wc -l | tr -d " ")
if [ "$ALL" -gt "$MINE" ]; then
    echo "  注意：其他用户会话中仍有 $((ALL - MINE)) 个实例在运行，将继续使用旧版本直到其注销。"
fi

echo "▸ 安装到 ${DEST}…"
# 必须用 ditto：cp -R 对 bundle 的扩展属性与签名元数据处理不可靠，可能导致签名失效
rm -rf "$DEST"
ditto "$SRC" "$DEST"

echo "▸ 校验安装结果…"
codesign --verify "$DEST" || { echo "✗ 安装后签名校验失败"; exit 1; }

REQ=$(codesign -d --requirements - "$DEST" 2>&1 | grep designated || true)
echo "  指定要求：${REQ#*designated => }"
if echo "$REQ" | grep -q "certificate leaf"; then
    echo "  ✓ 基于证书 —— 重新构建后 TCC 授权不会失效"
else
    echo ""
    echo "⚠️  当前是 ad-hoc 签名（指定要求为二进制哈希）。"
    echo "   每次重新构建都会让所有用户的「辅助功能 / 屏幕录制」授权失效。"
    echo "   建议先运行：bash Tools/make_cert.sh，然后重新 build + install。"
fi

cat <<EOF

✅ 已安装：$DEST

   启动：open "$DEST"

   其他用户：直接从 /Applications 启动即可，**无需重新授权** ——
   「辅助功能」「屏幕录制」记录在系统级 TCC 库中，不区分用户，
   且其指定要求只认身份不认路径。

   注意：其他用户会话中若已有旧实例在运行，会继续跑旧版本，
   直到该用户注销或手动退出为止。
EOF
