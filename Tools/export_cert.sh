#!/bin/bash
# 把 SwiftAltTab 的代码签名证书（含私钥）导出成 .p12，用于迁移到新 Mac。
#
# 为什么需要：证书私钥存在登录钥匙串里，复制项目文件夹**带不走**。
# 新机上没有它，build.sh 就会回退 ad-hoc 签名，于是每次重新构建
# 都会让已授予的「辅助功能 / 屏幕录制」权限失效。
# 把同一张证书带过去，代码签名的「指定要求」保持不变，授权一次就一直有效。
#
# 用法：bash Tools/export_cert.sh [输出路径]

set -euo pipefail
cd "$(dirname "$0")/.."

CN="${SWIFTALTTAB_IDENTITY:-SwiftAltTab Self Signed}"
OUT="${1:-SwiftAltTabSigning.p12}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if ! security find-identity -v -p codesigning 2>/dev/null | grep -qF "$CN"; then
    echo "✗ 钥匙串里找不到证书「${CN}」，没什么可导出的。"
    echo "  先运行：bash Tools/make_cert.sh"
    exit 1
fi

if [ -n "${SWIFTALTTAB_P12_PASS:-}" ]; then
    PASS="$SWIFTALTTAB_P12_PASS"
else
    read -r -s -p "为 .p12 设置一个密码（新机导入时要用）: " PASS; echo
    read -r -s -p "再输入一次确认: " PASS2; echo
    [ "$PASS" = "$PASS2" ] || { echo "✗ 两次输入不一致"; exit 1; }
fi
[ -n "$PASS" ] || { echo "✗ 密码不能为空（.p12 里是私钥，必须加密）"; exit 1; }

WORK="$(mktemp -d)"
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT
TMPPASS="transfer$$"

# security export 无法按名字挑单张证书，只能整体导出再筛。
# 这一步很重要：登录钥匙串里通常还有别的项目的代码签名证书，
# 直接把整包 .p12 带走等于把无关项目的私钥也泄露出去。
echo "▸ 从登录钥匙串导出…（若弹窗请点「允许」）"
security export -k "$KEYCHAIN" -t identities -f pkcs12 -P "$TMPPASS" -o "$WORK/all.p12"

openssl pkcs12 -in "$WORK/all.p12" -passin "pass:$TMPPASS" -nokeys           -out "$WORK/certs.pem" 2>/dev/null
openssl pkcs12 -in "$WORK/all.p12" -passin "pass:$TMPPASS" -nocerts -nodes   -out "$WORK/keys.pem"  2>/dev/null

awk -v d="$WORK" '/-----BEGIN CERTIFICATE-----/{n++} n>0{print > (d "/cert" n ".pem")}' "$WORK/certs.pem"
awk -v d="$WORK" '/-----BEGIN( RSA| EC)? PRIVATE KEY-----/{n++} n>0{print > (d "/key" n ".pem")}' "$WORK/keys.pem"

echo "▸ 挑出「${CN}」这一张（丢弃钥匙串里其他项目的证书与私钥）…"
CERT=""
for c in "$WORK"/cert*.pem; do
    [ -f "$c" ] || continue
    if openssl x509 -in "$c" -noout -subject 2>/dev/null | grep -qF "CN=$CN"; then CERT="$c"; break; fi
done
[ -n "$CERT" ] || { echo "✗ 导出包里找不到「${CN}」的证书"; exit 1; }

# 用公钥指纹把证书和它对应的私钥配对
CERT_PUB=$(openssl x509 -in "$CERT" -noout -pubkey 2>/dev/null | openssl md5)
KEY=""
for k in "$WORK"/key*.pem; do
    [ -f "$k" ] || continue
    if [ "$(openssl pkey -in "$k" -pubout 2>/dev/null | openssl md5)" = "$CERT_PUB" ]; then KEY="$k"; break; fi
done
[ -n "$KEY" ] || { echo "✗ 找不到与该证书配对的私钥"; exit 1; }

openssl pkcs12 -export -inkey "$KEY" -in "$CERT" -name "$CN" -passout "pass:$PASS" -out "$OUT"
chmod 600 "$OUT"

COUNT=$(openssl pkcs12 -in "$OUT" -passin "pass:$PASS" -nokeys 2>/dev/null | grep -c "BEGIN CERTIFICATE")
FP=$(openssl pkcs12 -in "$OUT" -passin "pass:$PASS" -nokeys 2>/dev/null \
     | openssl x509 -noout -fingerprint -sha1 2>/dev/null | sed 's/.*=//;s/://g')

cat <<EOF

✅ 已导出：$OUT  ($(du -h "$OUT" | cut -f1))
   包含证书：$COUNT 张（应为 1）
   证书指纹：$FP

⚠️  这个文件里含**私钥**，请当作密码对待：
   · 不要提交到 Git（项目 .gitignore 已忽略 *.p12）
   · 不要放进公共网盘或聊天工具
   · 迁移完成后可以从新机上删掉它（证书已进钥匙串）

新机上执行：bash Tools/import_cert.sh $(basename "$OUT")
EOF
