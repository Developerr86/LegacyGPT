#!/bin/bash
# Builds ChatGPT.ipa and/or Claude.ipa (ad-hoc signed with ldid, for TrollStore).
# Usage: ./build.sh [ChatGPT]
set -euo pipefail
cd "$(dirname "$0")"
APPS=("$@"); [ ${#APPS[@]} -eq 0 ] && APPS=(ChatGPT)

# Debug server: per-checkout random token (kept out of the source), fixed port per app.
[ -f .debug-token ] || (LC_ALL=C tr -dc 'a-zA-Z0-9' </dev/urandom | head -c 24 > .debug-token)
TOKEN=$(cat .debug-token)
debug_port() { case $1 in ChatGPT) echo 8777;; Claude) echo 8778;; *) echo 8779;; esac; }
proxy_port() { echo $(( $(debug_port "$1") + 10000 )); }
# Hosts whose JavaScript the in-app proxy lowers for iOS 15. Everything else is tunnelled untouched.
# ChatGPT is empty for now: chatgpt.com is HSTS-preloaded, and WebKit refuses the proxy certificate for
# HSTS hosts unless its CA is trusted device-wide (see README). Set to "chatgpt.com cdn.oaistatic.com" to enable.
rewrite_hosts() { case $1 in ChatGPT) echo "${CHATGPT_REWRITE_HOSTS:-}";; Claude) echo "assets-proxy.anthropic.com";; esac; }
BUILDNO=$(date +%Y%m%d%H%M)

SDK=$(xcrun -sdk iphoneos --show-sdk-path)
LIB=transform/build/libwctransform.a
if [ ! -f "$LIB" ] || [ -n "$(find transform -name '*.go' -newer "$LIB")" ] || [ transform/go.mod -nt "$LIB" ]; then
  echo "== libwctransform (esbuild for iOS)"
  (cd transform && CGO_ENABLED=1 GOOS=ios GOARCH=arm64 CC="$(xcrun -sdk iphoneos -f clang)" \
    CGO_CFLAGS="-isysroot $SDK -arch arm64 -miphoneos-version-min=15.0" \
    CGO_LDFLAGS="-isysroot $SDK -arch arm64 -miphoneos-version-min=15.0" \
    go build -buildmode=c-archive -trimpath -ldflags="-s -w" -o build/libwctransform.a .)
fi

# Proxy certificate: a private CA + leaf for the rewritten hosts, trusted only inside this app's
# web view (WKWebsiteDataStore _allowTLSCertificateChain:forHost:), never installed system-wide.
make_cert() {
  local A=$1 dir=certs/$1
  local hosts; hosts=$(rewrite_hosts "$A")
  if [ -f "$dir/mitm.p12" ] && [ "$(cat "$dir/hosts" 2>/dev/null)" = "$hosts" ]; then return; fi
  rm -rf "$dir"; mkdir -p "$dir"
  local san=""; for h in $hosts; do san="${san:+$san,}DNS:$h"; done
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$dir/ca.key" -out "$dir/ca.pem" -days 3650 \
    -subj "/CN=WebChatShell $A local CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -keyout "$dir/leaf.key" -out "$dir/leaf.csr" -subj "/CN=$(echo $hosts | cut -d' ' -f1)" 2>/dev/null
  printf "subjectAltName=%s\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\n" "$san" > "$dir/leaf.ext"
  openssl x509 -req -in "$dir/leaf.csr" -CA "$dir/ca.pem" -CAkey "$dir/ca.key" -CAcreateserial -out "$dir/leaf.pem" -days 800 -extfile "$dir/leaf.ext" 2>/dev/null
  openssl pkcs12 -export -inkey "$dir/leaf.key" -in "$dir/leaf.pem" -certfile "$dir/ca.pem" -out "$dir/mitm.p12" \
    -passout pass:webchatshell -legacy -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1
  echo "$hosts" > "$dir/hosts"
}

for A in "${APPS[@]}"; do
  echo "== $A"
  B=build/$A; APP=$B/Payload/$A.app
  rm -rf "$B"; mkdir -p "$APP"
  xcrun -sdk iphoneos swiftc -target arm64-apple-ios15.0 -O -parse-as-library \
    -module-name WebChatShell -import-objc-header Sources/Bridging.h \
    Sources/*.swift "$LIB" -framework Security -framework CoreFoundation -lresolv \
    -o "$APP/$A"
  cp Resources/*.js "$APP/"
  [ -n "$(rewrite_hosts "$A")" ] && make_cert "$A"
  cp "Apps/$A/Info.plist" "$APP/Info.plist"
  if [ -n "$(rewrite_hosts "$A")" ]; then cp "certs/$A/mitm.p12" "$APP/"; fi
  PB=(/usr/libexec/PlistBuddy -c "Add :WCDebugToken string $TOKEN" -c "Add :WCDebugPort integer $(debug_port "$A")"
      -c "Add :WCProxyPort integer $(proxy_port "$A")" -c "Add :WCRewriteHosts array" -c "Set :CFBundleVersion $BUILDNO")
  i=0; for h in $(rewrite_hosts "$A"); do PB+=(-c "Add :WCRewriteHosts:$i string $h"); i=$((i+1)); done
  "${PB[@]}" "$APP/Info.plist"
  plutil -convert binary1 "$APP/Info.plist"
  printf 'APPL????' > "$APP/PkgInfo"
  for spec in "AppIcon60x60@2x:120" "AppIcon60x60@3x:180" "AppIcon76x76@2x~ipad:152" "AppIcon76x76~ipad:76" "AppIcon83.5x83.5@2x~ipad:167"; do
    # Apps/<App>/icon.png (1024, opaque) wins; icon.svg is the fallback.
    if [ -f "Apps/$A/icon.png" ]; then sips -z "${spec##*:}" "${spec##*:}" "Apps/$A/icon.png" --out "$APP/${spec%%:*}.png" >/dev/null
    else rsvg-convert -w "${spec##*:}" -h "${spec##*:}" "Apps/$A/icon.svg" -o "$APP/${spec%%:*}.png"; fi
  done
  BID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "Apps/$A/Info.plist")
  ldid -S"entitlements.plist" -I"$BID" "$APP/$A"
  rm -f "build/$A.ipa"; (cd "$B" && zip -qry "../$A.ipa" Payload)
  echo "built build/$A.ipa ($(du -h "build/$A.ipa" | cut -f1))"
done
