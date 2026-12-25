#!/usr/bin/env bash
set -euo pipefail

# setup-cert.sh: 创建并导入固定的本地代码签名证书
#
# 背景与原理：
# macOS TCC 辅助功能权限在默认 ad-hoc 签名下会绑定二进制的代码哈希（cdhash）。
# 每次重新编译，哈希改变，TCC 授权就会失效，迫使用户每次都去「系统设置 > 辅助功能」重新授权。
# 本脚本在本地登录钥匙串中生成并导入一个固定的自签名证书（gemini-allow-local-code-sign）。
# 配合固定 identifier（local.gemini-allow）签名后，TCC 绑定的是 Designated Requirement
# (identifier + 证书公钥指纹)，无论后续如何重编译代码，系统辅助功能授权永久生效，无需重复勾选。

SIGN_ID="gemini-allow-local-code-sign"
KEYCHAIN="${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
CERT_DIR="${CERT_DIR:-$HOME/.local/share/gemini-allow-sign}"

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -q "\"$SIGN_ID\""; then
    echo "==> 代码签名证书 '$SIGN_ID' 已就绪，跳过生成。"
    exit 0
fi

# 清理钥匙串中已存在但无效或未受信任的同名旧证书，避免 codesign 报 ambiguous / no identity found
while security find-certificate -c "$SIGN_ID" "$KEYCHAIN" >/dev/null 2>&1; do
    echo "==> 清理无效的旧证书 '$SIGN_ID'..."
    security delete-certificate -c "$SIGN_ID" "$KEYCHAIN"
done

echo "==> 正在生成本地自签名代码签名证书..."
mkdir -p "$CERT_DIR"
cd "$CERT_DIR"

# 1. 生成 10 年有效的自签名代码签名证书（包含 macOS codesign 必需的扩展字段）
openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem -days 3650 -nodes \
    -subj "/CN=$SIGN_ID" \
    -addext "basicConstraints = critical, CA:FALSE" \
    -addext "keyUsage = critical, digitalSignature" \
    -addext "extendedKeyUsage = critical, codeSigning"
chmod 600 key.pem

# 2. 判断 openssl 是否支持 -legacy（OpenSSL 3/4 需要，macOS 自带 LibreSSL 不需要）
LEGACY_FLAG=""
if openssl pkcs12 -help 2>&1 | grep -q -- -legacy; then
    LEGACY_FLAG="-legacy"
fi

# 3. 导出为兼容 macOS Security 框架的 PKCS#12
openssl pkcs12 -export -out sign.p12 -inkey key.pem -in cert.pem \
    -passout pass:gemini-allow $LEGACY_FLAG
chmod 600 sign.p12

# 4. 导入登录钥匙串，并授权 /usr/bin/codesign 使用
echo "==> 导入证书与私钥至登录钥匙串 ($KEYCHAIN)..."
security import sign.p12 -k "$KEYCHAIN" -P gemini-allow -T /usr/bin/codesign

# 5. 将自签名证书设为受信任的代码签名证书，否则 codesign 会报 no identity found
echo "==> 设置代码签名信任策略（系统可能会弹窗要求验证密码或触控 ID）..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" cert.pem

echo "==> 证书 '$SIGN_ID' 安装完成！"
