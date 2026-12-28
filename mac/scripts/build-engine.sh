#!/bin/bash
# Builds FreeRDP as static libraries into vendor/. Run once, before build.sh.
# Needs: Xcode Command Line Tools, cmake, and OpenSSL 3 + Jansson (static libraries).
#   CMAKE=/path/to/cmake  OPENSSL=/opt/homebrew/opt/openssl@3  JANSSON=/opt/homebrew/opt/jansson
set -euo pipefail
cd "$(dirname "$0")/.."
VER=3.35.0
SHA=573106e98d0a5cc74d7321ac0966bc0a73a5e02f2c0acca72a2de30fbe39acb8
CMAKE=${CMAKE:-cmake}; OPENSSL=${OPENSSL:-/opt/homebrew/opt/openssl@3}; JANSSON=${JANSSON:-/opt/homebrew/opt/jansson}
W=${WORK:-$PWD/.engine}; mkdir -p "$W" vendor/lib vendor/include vendor/licenses
if [ ! -d "$W/freerdp-$VER" ]; then
  curl -fsSL -o "$W/f.tgz" "https://github.com/FreeRDP/FreeRDP/releases/download/$VER/freerdp-$VER.tar.gz"
  echo "$SHA  $W/f.tgz" | shasum -a 256 -c -
  tar xzf "$W/f.tgz" -C "$W"
fi
SRC="$W/freerdp-$VER"; B="$W/build"
export PKG_CONFIG_PATH="$JANSSON/lib/pkgconfig"
"$CMAKE" -S "$SRC" -B "$B" -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DBUILD_SHARED_LIBS=OFF -DWITH_CLIENT_COMMON=ON -DWITH_CLIENT=OFF -DWITH_CLIENT_SDL=OFF -DWITH_SERVER=${TEST_SERVER:-OFF} -DWITH_SAMPLE=${TEST_SERVER:-OFF} \
  -DWITH_SHADOW=OFF -DWITH_PROXY=OFF -DWITH_PLATFORM_SERVER=OFF -DWITH_X11=OFF -DWITH_MANPAGES=OFF \
  -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_VIDEO_FFMPEG=OFF -DWITH_DSP_FFMPEG=OFF -DWITH_FUSE=OFF -DWITH_KRB5=OFF -DWITH_PCSC=OFF \
  -DWITH_SMARTCARD_EMULATE=OFF -DWITH_CUPS=OFF -DCHANNEL_URBDRC=OFF -DWITH_WEBVIEW=OFF -DWITH_CCACHE=OFF \
  -DWITH_AAD=ON -DWITH_WINPR_JSON=ON -DWITH_JANSSON_REQUIRED=ON -DWITH_JSONC_DISABLED=ON -DWITH_CJSON_DISABLED=ON -DWITH_FIDO2=OFF -DWITH_OPUS=OFF \
  -DWITH_CLANG_FORMAT=OFF -DOPENSSL_ROOT_DIR="$OPENSSL" -DOPENSSL_USE_STATIC_LIBS=ON -DCMAKE_PREFIX_PATH="$JANSSON" -DCMAKE_IGNORE_PREFIX_PATH=/opt/homebrew
make -C "$B" -j"$(sysctl -n hw.perflevel0.physicalcpu)"
find "$B" -name 'lib*.a' -exec cp -f {} vendor/lib/ \;
cp -f "$OPENSSL/lib/libssl.a" "$OPENSSL/lib/libcrypto.a" "$JANSSON/lib/libjansson.a" vendor/lib/
chmod u+w vendor/lib/*.a
for d in "$SRC/include" "$SRC/winpr/include" "$B/include" "$B/winpr/include"; do cp -R "$d/" vendor/include/; done
cp -f "$SRC/LICENSE" vendor/licenses/FreeRDP.txt
cp -f "$OPENSSL/LICENSE.txt" vendor/licenses/OpenSSL.txt
cp -f "$JANSSON/LICENSE" vendor/licenses/Jansson.txt
echo "Engine ready in vendor/"
