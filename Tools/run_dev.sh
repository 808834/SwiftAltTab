#!/bin/bash
# 退出当前会话的旧实例、校验签名与回归测试，并启动构建区测试版。
#
# 用法：
#   bash Tools/run_dev.sh              # 启动 build/SwiftAltTab.app
#   bash Tools/run_dev.sh --staged     # 启动 build/release/SwiftAltTab.app
#   bash Tools/run_dev.sh <app路径>    # 启动指定 .app

set -euo pipefail
cd "$(dirname "$0")/.."

NAME="SwiftAltTab"
APP="build/$NAME.app"
if [[ "${1:-}" == "--staged" || "${1:-}" == "--release" ]]; then
    APP="build/release/$NAME.app"
elif [[ -n "${1:-}" ]]; then
    APP="$1"
fi

APP="$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
BIN="$APP/Contents/MacOS/$NAME"
INSTALLED_BIN="/Applications/$NAME.app/Contents/MacOS/$NAME"

[[ -x "$BIN" ]] || { echo "✗ 找不到可执行文件：${BIN}（请先运行 bash build.sh dev 或 bash build.sh）" >&2; exit 1; }

ME="$(/usr/bin/id -u)"
CONSOLE_OWNER="$(/usr/bin/stat -f %u /dev/console 2>/dev/null || echo "")"
if [[ -n "$CONSOLE_OWNER" && "$CONSOLE_OWNER" != "$ME" ]]; then
    echo "✗ 当前账号不是活跃图形桌面会话用户，请在当前登录桌面的终端中运行。" >&2
    exit 1
fi

stop_user_instances() {
    local target="$1"
    if /usr/bin/pgrep -u "$ME" -f "$target" >/dev/null 2>&1; then
        /usr/bin/pkill -TERM -u "$ME" -f "$target" || true
        for _ in {1..25}; do
            /usr/bin/pgrep -u "$ME" -f "$target" >/dev/null 2>&1 || return 0
            /bin/sleep 0.2
        done
        echo "✗ 无法退出正在运行的实例：$target" >&2
        exit 1
    fi
}

# 重签名前先退出当前账号已打开的同路径测试版，避免修改运行中进程的磁盘签名导致崩溃。
echo "▸ 检查并退出当前会话中的旧实例…"
stop_user_instances "$BIN"

if [[ -d "/Applications/$NAME.app" ]]; then
    installed_req="$(/usr/bin/codesign -dr - "/Applications/$NAME.app" 2>&1 || true)"
    if [[ "$installed_req" == *'certificate leaf = H"'* ]]; then
        /bin/bash Tools/sign_like_installed.sh "$APP"
    else
        /usr/bin/codesign --verify --strict "$APP"
    fi
else
    /usr/bin/codesign --verify --strict "$APP"
fi

echo "▸ 运行回归自检 (--docktest / --mrutest)…"
"$BIN" --docktest >/dev/null
"$BIN" --mrutest >/dev/null

# 退出当前账号下的其他 SwiftAltTab 实例（例如 /Applications 正式版），避免热键双开冲突。
stop_user_instances "$NAME.app/Contents/MacOS/$NAME"

echo "▸ 启动测试版：$APP"
/usr/bin/open -n "$APP"

NEW_PID=""
for _ in {1..20}; do
    NEW_PID="$(/usr/bin/pgrep -u "$ME" -f "$BIN" | head -n 1 || true)"
    [[ -n "$NEW_PID" ]] && break
    /bin/sleep 0.2
done

[[ -n "$NEW_PID" ]] || { echo "✗ 未检测到新启动的测试版进程，请检查系统启动提示。" >&2; exit 1; }
echo "✅ 测试版已启动 (pid $NEW_PID)"
