#!/bin/sh
# Makes the certificates for the TLS tests (#0013): a test CA, and one server certificate from it
# for each of two host names. Nothing trusts this CA.
#
#   scripts/make-test-ca.sh
#
# Writes to the ignored folder .test-identity/mail/ and does nothing if it is already complete:
#   ca.der, mail.example.com.p12 and .der, other.example.com.p12 and .der
#
# It only runs openssl on files: no Keychain, no trust settings. Tests import the .p12 files in
# memory. OPENSSL chooses the program; both LibreSSL (/usr/bin/openssl) and OpenSSL 3 work.
set -eu
OPENSSL=${OPENSSL:-openssl}
PASSWORD=photonmail-test
PARENT=$(cd "$(dirname "$0")/.." && pwd)/.test-identity
OUT=$PARENT/mail

# Certificates about to expire are replaced.
is_complete() {
  for name in ca.der mail.example.com.p12 mail.example.com.der other.example.com.p12 other.example.com.der; do
    [ -s "$OUT/$name" ] || return 1
  done
  "$OPENSSL" x509 -inform der -in "$OUT/other.example.com.der" -noout -checkend 86400 >/dev/null 2>&1
}
if is_complete; then exit 0; fi

mkdir -p "$PARENT"
TMP=$(mktemp -d "$PARENT/.tmp.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"

# LibreSSL ignores -subj beside a config with `prompt = no`, and its `x509 -req` can't copy
# extensions from the request. So names and extensions both come from files.
cat >ca.cnf <<END
[req]
distinguished_name = name
x509_extensions = ca
prompt = no
[name]
CN = PhotonMail Test CA
[ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
END
"$OPENSSL" ecparam -name prime256v1 -genkey -noout -out ca.key
"$OPENSSL" req -x509 -new -sha256 -key ca.key -config ca.cnf -days 365 -out ca.pem
"$OPENSSL" x509 -in ca.pem -outform der -out ca.der

serial=1
for host in mail.example.com other.example.com; do
  serial=$((serial + 1))
  cat >leaf.ext <<END
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:$host
END
  printf '[req]\ndistinguished_name = name\nprompt = no\n[name]\nCN = %s\n' "$host" >leaf.cnf
  # LibreSSL drops the zero byte that 1 key in 256 starts with, and macOS then finds no identity in
  # the .p12 (#0024). A key of full length has 121 bytes.
  tries=0
  length=0
  until [ "$length" -eq 121 ]; do
    tries=$((tries + 1))
    if [ "$tries" -gt 10 ]; then
      echo "make-test-ca: no usable key after 10 tries" >&2
      exit 1
    fi
    "$OPENSSL" ecparam -name prime256v1 -genkey -noout -out leaf.key
    length=$(($("$OPENSSL" ec -in leaf.key -outform der 2>/dev/null | wc -c)))
  done
  "$OPENSSL" req -new -sha256 -key leaf.key -config leaf.cnf -out leaf.csr
  "$OPENSSL" x509 -req -sha256 -in leaf.csr -CA ca.pem -CAkey ca.key -set_serial "$serial" \
    -days 364 -extfile leaf.ext -out leaf.pem 2>/dev/null
  # Named algorithms, as in PhotonHTTP: it found OpenSSL 3's default unreliable with SecPKCS12Import.
  "$OPENSSL" pkcs12 -export -inkey leaf.key -in leaf.pem -name "$host" -out "$host.p12" \
    -passout "pass:$PASSWORD" -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
  "$OPENSSL" x509 -in leaf.pem -outform der -out "$host.der"
done

mkdir new
for file in ca.der mail.example.com.p12 mail.example.com.der other.example.com.p12 other.example.com.der; do
  mv "$file" "new/$file"
done
# Several test programs may do this at the same time. The whole folder is put in place in one step, so there is never a mix of
# two sets (#0060). Whoever comes later keeps the set that is there.
if ! is_complete; then
  if [ -e "$OUT" ]; then mv "$OUT" old 2>/dev/null || true; fi
  mv new "$OUT" 2>/dev/null || true
  # If the folder appeared just before that, `mv` puts the new one into it.
  rm -rf "$OUT/new"
fi
is_complete
