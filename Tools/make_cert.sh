#!/bin/bash
# 生成一张自签名「代码签名」证书并导入登录钥匙串（只需运行一次）。
#
# 为什么需要它：
#   ad-hoc 签名（codesign --sign -）的「指定要求」是二进制的 cdhash，
#   每次重新编译 cdhash 都会变，系统 TCC 就认不出这还是同一个 app，
#   于是刚授予的「辅助功能 / 屏幕录制」权限立刻失效。
#   换成自签名证书后，指定要求变成 (bundle id + 证书指纹)，
#   证书不变则权限跨重建一直有效。
#
# 用法：bash Tools/make_cert.sh
# 过程中系统可能弹出钥匙串授权对话框，请输入登录密码并选择「始终允许」。

set -euo pipefail

CN="${1:-SwiftAltTab Self Signed}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
P12_PASS="swiftalttab"

if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$CN"; then
    echo "✅ 代码签名证书「${CN}」已存在，无需重复创建。"
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "▸ 生成自签名证书「${CN}」…"
cat > "$WORK/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions    = ext
prompt             = no

[dn]
CN = $CN

[ext]
basicConstraints     = critical,CA:false
keyUsage             = critical,digitalSignature
extendedKeyUsage     = critical,codeSigning
subjectKeyIdentifier = hash
EOF

openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
    -config "$WORK/openssl.cnf" 2>/dev/null

openssl pkcs12 -export -legacy \
    -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
    -out "$WORK/identity.p12" -name "$CN" -passout "pass:$P12_PASS" 2>/dev/null \
  || openssl pkcs12 -export \
    -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
    -out "$WORK/identity.p12" -name "$CN" -passout "pass:$P12_PASS"

echo "▸ 导入登录钥匙串…"
# -A：允许所有程序使用该私钥，避免 codesign 每次弹「允许访问密钥」
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$P12_PASS" -A

echo "▸ 设置为受信任的代码签名证书（可能弹出密码框）…"
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/cert.pem"

echo ""
if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$CN"; then
    echo "✅ 完成。现在运行 bash build.sh 即可使用稳定签名。"
else
    cat <<EOF
⚠️  自动创建未成功。请手工创建（一次性）：

    1. 打开「钥匙串访问」
    2. 菜单：钥匙串访问 → 证书助理 → 创建证书…
    3. 名称填：$CN
       身份类型：自签名根证书
       证书类型：代码签名
       勾选「让我覆盖这些默认值」，其余一路下一步
    4. 创建后回到终端运行 bash build.sh

EOF
    exit 1
fi
