#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${1:-RefractDisplay Dev}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"${CERT_NAME}\""; then
    echo "すでに有効な証明書 '${CERT_NAME}' が存在します。"
    security find-identity -v -p codesigning | grep "\"${CERT_NAME}\""
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cnf" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_codesign
prompt = no

[req_distinguished_name]
CN = ${CERT_NAME}

[v3_codesign]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid,issuer
EOF

echo "[1/3] 自己署名コード署名証明書を生成中 (${CERT_NAME})..."
openssl genrsa -out "$TMP_DIR/key.pem" 2048 2>/dev/null
openssl req -new -x509 \
    -key "$TMP_DIR/key.pem" \
    -out "$TMP_DIR/cert.pem" \
    -days 3650 \
    -config "$TMP_DIR/cert.cnf"

echo "[2/3] ログインキーチェーンへ秘密鍵をインポート中..."
security import "$TMP_DIR/key.pem" \
    -k "$KEYCHAIN" \
    -T /usr/bin/codesign \
    -T /usr/bin/security

echo "[3/3] 証明書をコード署名用に信頼設定中（macOS のパスワード認証ダイアログが出ます）..."
security add-trusted-cert \
    -r trustRoot \
    -p codeSign \
    -k "$KEYCHAIN" \
    "$TMP_DIR/cert.pem"

echo ""
echo "登録されたコード署名証明書:"
security find-identity -v -p codesigning | grep "\"${CERT_NAME}\"" || true
echo ""
echo "完了しました！続けて ./scripts/build_app.sh を実行してください。"
