#!/usr/bin/env bash
# Build entry/libs/arm64-v8a/libvtunnel.so: cloudflared as an in-process c-shared
# library for the app's public access (Cloudflare Quick Tunnel, no account needed).
# Like libnode.so, the result is not committed (entry/libs/ is gitignored).
#
# Run on the Mac with DevEco Studio. Needs Go >= the version in cloudflared's go.mod
# (GO=/path/to/go) and a cloudflared 2026.11.2 source tree with vendored modules
# (`go mod vendor`), because the Mac cannot reach the Go module proxy.
#
# Why it looks like this (all found on the emulator):
# - GOOS=android: linux/arm64 c-shared uses initial-exec TLS, which musl refuses
#   to dlopen; Go's android target avoids ELF TLS. liblog is stubbed out.
# - netgo: the cgo resolver does not build for android against musl; the Go
#   resolver is pointed at TCP in vitreus_export.go (HarmonyOS denies SO_BROADCAST,
#   which Go sets on UDP sockets).
# - cmd/cloudflared/main.go gets one line exposing its shutdown channel.
set -euo pipefail
SRC=${1:?usage: build-vtunnel.sh <cloudflared-source-dir> [output.so]}
OUT=${2:-$(cd "$(dirname "$0")/../.." && pwd)/entry/libs/arm64-v8a/libvtunnel.so}
GO=${GO:-go}
NDK=${OHOS_NATIVE:-/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native}
CC="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

cp "$(dirname "$0")/vitreus_export.go" "$SRC/cmd/cloudflared/vitreus_export.go"
grep -q 'vitreusShutdownC = graceShutdownC' "$SRC/cmd/cloudflared/main.go" ||
  sed -i '' 's/^	graceShutdownC := make(chan struct{})$/&\
	vitreusShutdownC = graceShutdownC/' "$SRC/cmd/cloudflared/main.go"
grep -q 'vitreusShutdownC = graceShutdownC' "$SRC/cmd/cloudflared/main.go"

cat > "$WORK/log.c" <<'C'
#include <stdarg.h>
int __android_log_write(int p, const char *t, const char *m) { return 0; }
int __android_log_vprint(int p, const char *t, const char *f, va_list a) { return 0; }
int __android_log_print(int p, const char *t, const char *f, ...) { return 0; }
C
"$CC" --sysroot="$NDK/sysroot" -fPIC -c "$WORK/log.c" -o "$WORK/log.o"
"$NDK/llvm/bin/llvm-ar" rcs "$WORK/liblog.a" "$WORK/log.o"

cd "$SRC"
CGO_ENABLED=1 GOOS=android GOARCH=arm64 CC="$CC" GOFLAGS=-mod=vendor \
  CGO_CFLAGS="--sysroot=$NDK/sysroot" CGO_LDFLAGS="--sysroot=$NDK/sysroot -L$WORK" \
  "$GO" build -buildmode=c-shared -trimpath -tags netgo,osusergo \
  -ldflags "-s -w -X main.Version=2026.11.2-vitreus" -o "$OUT" ./cmd/cloudflared
rm -f "${OUT%.so}.h"
if "$NDK/llvm/bin/llvm-readelf" -r "$OUT" | grep -qi tls; then
  echo "unexpected TLS relocations in $OUT" >&2
  exit 1
fi
echo "built $OUT"
