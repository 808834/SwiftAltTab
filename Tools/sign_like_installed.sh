#!/bin/bash
# 用已安装版的自签名证书指纹给构建产物签名并做双向校验（仅操作 build/，不改 /Applications）。
#
# 用法：
#   bash Tools/sign_like_installed.sh              # 签名 build/SwiftAltTab.app
#   bash Tools/sign_like_installed.sh --release    # 签名 build/release/SwiftAltTab.app
#   bash Tools/sign_like_installed.sh <app路径>    # 签名指定构建产物
#   bash Tools/sign_like_installed.sh --check      # 仅检查当前钥匙串是否持有原签名身份

set -euo pipefail
cd "$(dirname "$0")/.."

installed="/Applications/SwiftAltTab.app"
mode="${1:-}"
app="build/SwiftAltTab.app"
if [[ "$mode" == "--release" || "$mode" == "--staged" ]]; then
    app="build/release/SwiftAltTab.app"
elif [[ -n "$mode" && "$mode" != "--check" ]]; then
    app="$mode"
fi

[[ -d "$installed" ]] || {
    echo "✗ 未找到 ${installed}，无法提取已安装版证书指纹。" >&2
    exit 1
}

requirement=$(/usr/bin/codesign -dr - "$installed" 2>&1 | sed -n 's/^designated => //p')
fingerprint=$(printf '%s\n' "$requirement" | sed -nE 's/^identifier "com\.junru\.SwiftAltTab" and certificate leaf = H"([a-fA-F0-9]{40})"$/\1/p' | tr '[:lower:]' '[:upper:]')
if [[ -z "$fingerprint" ]]; then
    echo "✗ 无法确定安装版的原始自签名证书，已停止。" >&2
    exit 1
fi
echo "▸ 安装版签名证书：$fingerprint"

if [[ "$mode" == "--check" ]]; then
    if ! /usr/bin/security find-identity -v -p codesigning | grep -iF "$fingerprint" >/dev/null; then
        echo "✗ 当前钥匙串无法提供原签名身份。请在原登录账号下检查证书和私钥，或恢复原 .p12 备份。已保留原构建。" >&2
        exit 1
    fi
    exit 0
fi

[[ -d "$app" && ! "$app" -ef "$installed" ]] || {
    echo "✗ 需要独立的构建产物目录：$app" >&2
    exit 1
}

verify_match() {
    local new_requirement
    new_requirement=$(/usr/bin/codesign -dr - "$app" 2>&1 | sed -n 's/^designated => //p') || return 1
    [[ -n "$new_requirement" ]] &&
        /usr/bin/codesign --verify --strict -R "=$requirement" "$app" &&
        /usr/bin/codesign --verify --strict -R "=$new_requirement" "$installed"
}

if ! verify_match 2>/dev/null; then
    # 只按完整指纹选择，避免钥匙串里存在多个同名证书时选错。
    if ! /usr/bin/codesign --force --identifier com.junru.SwiftAltTab --sign "$fingerprint" "$app"; then
        echo "✗ 无法使用原签名身份。请在「钥匙串访问 → 我的证书」里检查原证书及其私钥，确认登录钥匙串已解锁。" >&2
        echo "  如已丢失，请从原来的 .p12 备份恢复。未生成新证书或改用临时签名。" >&2
        exit 1
    fi
    verify_match || { echo "✗ 两个版本的签名要求不兼容，已停止。" >&2; exit 1; }
fi
echo "  ✓ 签名校验通过，构建产物与安装版代码身份一致"
