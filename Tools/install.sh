#!/bin/bash
# 把构建产物安全安装到 /Applications，供本机所有用户使用。
#
# 特性：
# - 若已安装版使用自签名证书，自动对齐并做双向签名要求校验，保留 TCC 授权
# - 安装前自动跑 --docktest / --mrutest 回归自检
# - 自动备份原 /Applications/SwiftAltTab.app 到 build/backup.XXXXXXXX/SwiftAltTab.zip
# - 通过同卷暂存目录原子替换，中途失败自动回滚旧版
#
# 用法：
#   bash Tools/install.sh              # 安装 build/SwiftAltTab.app（先跑 bash build.sh）
#   bash Tools/install.sh --staged     # 安装 build/release/SwiftAltTab.app（先跑 bash build.sh stage-release）
#   bash Tools/install.sh <app路径>    # 安装指定构建产物

set -euo pipefail
cd "$(dirname "$0")/.."

NAME="SwiftAltTab"
EXE="Contents/MacOS/$NAME"
DEST="/Applications/$NAME.app"

MODE="${1:-}"
if [[ "$MODE" == "--staged" || "$MODE" == "--release" ]]; then
    SRC="build/release/$NAME.app"
elif [[ -n "$MODE" ]]; then
    SRC="$MODE"
elif [[ -d "build/$NAME.app" ]]; then
    SRC="build/$NAME.app"
elif [[ -d "build/release/$NAME.app" ]]; then
    SRC="build/release/$NAME.app"
else
    SRC="build/$NAME.app"
fi

[[ -x "$SRC/$EXE" ]] || {
    echo "✗ 找不到待安装产物 ${SRC}，请先运行：bash build.sh（或 bash build.sh stage-release）" >&2
    exit 1
}
[[ ! -L "$DEST" ]] || {
    echo "✗ 目标路径 ${DEST} 是符号链接，拒绝覆盖" >&2
    exit 1
}
[[ -w /Applications ]] || {
    echo "✗ 当前账号无权写入 /Applications，请使用管理员账号执行" >&2
    exit 1
}

ME="$(/usr/bin/id -u)"
if /usr/bin/pgrep -u "$ME" -f "$NAME.app/$EXE" >/dev/null 2>&1; then
    echo "▸ 终止当前用户正在运行的实例…"
    /usr/bin/pkill -TERM -u "$ME" -f "$NAME.app/$EXE" || true
    for _ in {1..25}; do
        /usr/bin/pgrep -u "$ME" -f "$NAME.app/$EXE" >/dev/null 2>&1 || break
        /bin/sleep 0.2
    done
    if /usr/bin/pgrep -u "$ME" -f "$NAME.app/$EXE" >/dev/null 2>&1; then
        echo "✗ 当前会话中的 SwiftAltTab 仍未退出，已停止安装并保留现有版本" >&2
        exit 1
    fi
fi

echo "▸ 校验待安装产物签名…"
if [[ -d "$DEST" ]]; then
    INSTALLED_REQ="$(/usr/bin/codesign -dr - "$DEST" 2>&1 || true)"
    if [[ "$INSTALLED_REQ" == *'certificate leaf = H"'* ]]; then
        /bin/bash Tools/sign_like_installed.sh "$SRC"
    fi
fi
/usr/bin/codesign --verify --strict "$SRC" || { echo "✗ 源产物签名校验失败，中止安装" >&2; exit 1; }

echo "▸ 运行回归自检 (--docktest / --mrutest)…"
"$SRC/$EXE" --docktest >/dev/null
"$SRC/$EXE" --mrutest >/dev/null

# 其他用户的实例会继续跑旧版本，直到其注销 —— 明确告知，而不是静默
ALL="$( { /usr/bin/pgrep -f "$NAME.app/$EXE" || true; } | /usr/bin/wc -l | /usr/bin/tr -d ' ' )"
MINE="$( { /usr/bin/pgrep -u "$ME" -f "$NAME.app/$EXE" || true; } | /usr/bin/wc -l | /usr/bin/tr -d ' ' )"
if [[ "$ALL" -gt "$MINE" ]]; then
    echo "  注意：其他用户会话中仍有 $((ALL - MINE)) 个实例在运行，将继续使用旧版本直到其退出或注销。"
fi

if [[ -d "$DEST" ]]; then
    mkdir -p build
    BACKUP="$(/usr/bin/mktemp -d "$PWD/build/backup.XXXXXXXX")"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$DEST" "$BACKUP/$NAME.zip"
    /usr/bin/unzip -tq "$BACKUP/$NAME.zip" >/dev/null
    echo "▸ 已备份旧版到 $BACKUP/$NAME.zip"
fi

echo "▸ 暂存并原子替换 ${DEST}…"
STAGE="$(/usr/bin/mktemp -d /Applications/.SwiftAltTab.XXXXXXXX)"
rollback() {
    if [[ -d "$STAGE/previous" ]]; then
        if [[ -d "$DEST" ]]; then /bin/mv "$DEST" "$STAGE/failed" 2>/dev/null || true; fi
        /bin/mv "$STAGE/previous" "$DEST"
        echo "✗ 安装未完成，已自动恢复旧版" >&2
    fi
    /bin/rm -rf "$STAGE" 2>/dev/null || true
}
trap rollback EXIT

/usr/bin/ditto "$SRC" "$STAGE/new.app"
/usr/bin/codesign --verify --strict "$STAGE/new.app"
/usr/bin/cmp "$SRC/$EXE" "$STAGE/new.app/$EXE"

if [[ -d "$DEST" ]]; then
    /bin/mv "$DEST" "$STAGE/previous"
fi
/bin/mv "$STAGE/new.app" "$DEST"
/usr/bin/codesign --verify --strict "$DEST"
/usr/bin/cmp "$SRC/$EXE" "$DEST/$EXE"

trap - EXIT
/bin/rm -rf "$STAGE"

REQ="$(/usr/bin/codesign -d --requirements - "$DEST" 2>&1 | /usr/bin/grep designated || true)"
echo "  指定要求：${REQ#*designated => }"
if echo "$REQ" | /usr/bin/grep -q "certificate leaf"; then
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
EOF
