#!/bin/bash
# 在新 Mac 上导入 export_cert.sh 导出的代码签名证书。
#
# 导入后 build.sh 会用回同一张证书，代码签名的「指定要求」保持不变，
# 于是系统里已授予的「辅助功能 / 屏幕录制」权限不会因为重新构建而失效。
#
# 用法：bash Tools/import_cert.sh [SwiftAltTabSigning.p12]

set -euo pipefail
cd "$(dirname "$0")/.."

CN="${SWIFTALTTAB_IDENTITY:-SwiftAltTab Self Signed}"
P12="${1:-SwiftAltTabSigning.p12}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

[ -f "$P12" ] || { echo "✗ 找不到 $P12"; echo "  在旧机上先运行：bash Tools/export_cert.sh"; exit 1; }

if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$CN"; then
    echo "✅ 证书「${CN}」已在钥匙串里，无需导入。"
    exit 0
fi

if [ -n "${SWIFTALTTAB_P12_PASS:-}" ]; then
    PASS="$SWIFTALTTAB_P12_PASS"
else
    read -r -s -p "输入 .p12 的密码: " PASS; echo
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "▸ 导入登录钥匙串…"
# -A：允许所有程序使用私钥，避免 codesign 每次弹「允许访问密钥」
security import "$P12" -k "$KEYCHAIN" -P "$PASS" -A

echo "▸ 设置为受信任的代码签名证书（可能弹出密码框）…"
# add-trusted-cert 需要 PEM 格式的证书。导入后证书已在钥匙串里，
# 直接用 security 取公钥部分即可 —— 不依赖 openssl，也不用再碰私钥。
security find-certificate -c "$CN" -p > "$WORK/cert.pem"
[ -s "$WORK/cert.pem" ] || { echo "✗ 导入后在钥匙串里找不到「${CN}」"; exit 1; }
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/cert.pem"

echo ""
if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$CN"; then
    echo "✅ 导入成功。现在运行 bash build.sh，签名身份与旧机一致。"
    echo "   核对指定要求（应含 certificate leaf 而非 cdhash）："
    echo "     codesign -d --requirements - build/SwiftAltTab.app"
else
    echo "⚠️  导入后仍未出现在可用签名身份里。"
    echo "   可以打开「钥匙串访问」找到「${CN}」，双击 → 信任 →"
    echo "   「代码签名」设为「始终信任」，然后重新运行本脚本确认。"
    exit 1
fi
