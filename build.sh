#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

NAME="SwiftAltTab"
BUNDLE_ID="com.junru.SwiftAltTab"
DEPLOY="13.0"                       # SMAppService（开机自启）需要 13.0
OUT="build/$NAME.app"
BIN="$OUT/Contents/MacOS/$NAME"
IDENTITY="${SWIFTALTTAB_IDENTITY:-SwiftAltTab Self Signed}"

# 构建模式：release（默认，-O 全模块优化，慢）/ dev（-Onone，快得多，用于反复调试）
MODE="${1:-release}"
if [[ "$MODE" == "stage-release" ]]; then
    OUT="build/release/$NAME.app"
    BIN="$OUT/Contents/MacOS/$NAME"
fi

# 在写入 build/ 前检查原签名身份，避免钥匙串不可用时覆盖上一次可用的构建。
reuse_installed=false
if [[ "$MODE" != "stage-release" && -z "${SWIFTALTTAB_IDENTITY:-}" && -d "/Applications/$NAME.app" ]]; then
    installed_req=$(codesign -dr - "/Applications/$NAME.app" 2>&1)
    if [[ "$installed_req" == *'certificate leaf = H"'* ]]; then
        /bin/bash Tools/sign_like_installed.sh --check
        reuse_installed=true
    fi
fi

# 注意：不做 rm -rf build —— 保持 .app 路径稳定，减少 TCC / LaunchServices 抖动
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"

# 源文件自动收集，新增文件无需改本脚本
SOURCES=()
while IFS= read -r f; do SOURCES+=("$f"); done < <(find Sources -name '*.swift' | sort)

if [ "$MODE" = "dev" ]; then
    OPT=(-Onone)
    echo "▸ 编译 (swiftc -Onone 快速模式, ${#SOURCES[@]} 个源文件)…"
else
    OPT=(-O)
    echo "▸ 编译 (swiftc -O, ${#SOURCES[@]} 个源文件)…"
fi

swiftc "${OPT[@]}" -swift-version 5 \
    -target "arm64-apple-macos$DEPLOY" \
    "${SOURCES[@]}" \
    -framework AppKit -framework Carbon -framework ApplicationServices \
    -framework ServiceManagement \
    -F /System/Library/PrivateFrameworks -framework SkyLight \
    -o "$BIN" 2>&1 | tee build.log

if [ "$MODE" != "dev" ]; then
    echo "▸ 裁剪体积 (strip)…"
    strip -x -S "$BIN"
fi

echo "▸ 拷贝 Info.plist / 图标…"
cp Resources/Info.plist "$OUT/Contents/Info.plist"
cp Resources/AppIcon.icns "$OUT/Contents/Resources/"

# 编译环境无法访问登录钥匙串时，只暂存正式版，安装时再用原证书签名。
if [[ "$MODE" == "stage-release" ]]; then
    echo "✅ 正式版已暂存到 ${OUT}，可在登录会话执行：bash Tools/install.sh --staged"
    exit 0
fi

# 稳定签名：证书不变则「辅助功能」授权可跨重建保留；ad-hoc 每次重建都会失效
if [[ "$reuse_installed" == true ]]; then
    /bin/bash Tools/sign_like_installed.sh
elif [[ -n "${SWIFTALTTAB_IDENTITY:-}" ]] || security find-identity -v -p codesigning 2>/dev/null | grep -F "$IDENTITY" >/dev/null; then
    echo "▸ 签名 (稳定标识: $IDENTITY)…"
    codesign --force --identifier "$BUNDLE_ID" --sign "$IDENTITY" "$OUT" >/dev/null
else
    echo "▸ 签名 (ad-hoc)…"
    codesign --force --identifier "$BUNDLE_ID" --sign - "$OUT" >/dev/null
    echo ""
    echo "⚠️  未找到代码签名证书「${IDENTITY}」，已回退 ad-hoc 签名。"
    echo "   ad-hoc 签名每次重新构建都会让已授予的「辅助功能」权限失效。"
    echo "   建议先运行一次：bash Tools/make_cert.sh"
fi
codesign --verify "$OUT"

echo ""
echo "✅ 完成: $OUT"
echo "   二进制体积: $(du -h "$BIN" | cut -f1)"
echo "   整个 .app 体积: $(du -sh "$OUT" | cut -f1)"
echo ""
echo "   启动: open \"$OUT\""
echo "   窗口列表    : \"$BIN\" --list"
echo "   AX 诊断输出 : \"$BIN\" --diagnose"
