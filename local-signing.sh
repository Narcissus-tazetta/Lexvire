#!/bin/zsh
# このMacだけで使う署名用の証明書を作る。作り直すたびにアクセシビリティの許可をやり直さずに済む。
# 専用のキーチェーンに置き、システムの信頼設定は変えない。配布用の署名には使えない。
set -eu
umask 077
folder=~/Library/Application\ Support/com.sakana.lexvire-signing
[[ ! -e $folder/signing.keychain-db ]] || { print -u2 "作成済み: $folder"; exit 1; }
mkdir -p $folder
work=$(mktemp -d)
trap 'rm -rf $work' EXIT
/usr/bin/openssl rand -hex 24 > $folder/password
print "[req]\ndistinguished_name=dn\nx509_extensions=v3\nprompt=no\n[dn]\nCN=Lexvire Local Signing\n[v3]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning" > $work/request
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config $work/request -keyout $work/key -out $work/certificate 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey $work/key -in $work/certificate -out $work/identity.p12 -passout file:$folder/password
password=$(<$folder/password)
security create-keychain -p $password $folder/signing.keychain-db
security import $work/identity.p12 -k $folder/signing.keychain-db -P $password -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k $password $folder/signing.keychain-db >/dev/null
