#!/bin/sh
# build-tsnet-ios.sh — builds the Go Tailscale library as a static archive for iOS.
#
# Upstream's crates/tsnet/build.rs builds a c-shared library (.dylib/.so), which cannot load
# on iOS outside the signed bundle. The iOS build links it statically into the Concord core
# (crates/tsnet/build.rs takes the archive path below).
#
# Usage: sh scripts/build-tsnet-ios.sh
#   Env: CONCORD_DIR (default: upstream/FlClash/concord),
#        TSNET_OUT_DIR (default: $CONCORD_DIR/target/tsnet-ios),
#        GO (default: go), GOFLAGS / GOPROXY pass through.
#   Output: $TSNET_OUT_DIR/libconcord_tsnet.a
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CONCORD_DIR=${CONCORD_DIR:-"$ROOT/upstream/FlClash/concord"}
GO_DIR="$CONCORD_DIR/crates/tsnet/go"
OUT_DIR=${TSNET_OUT_DIR:-"$CONCORD_DIR/target/tsnet-ios"}
GO=${GO:-go}

command -v "$GO" >/dev/null || { echo "build-tsnet-ios.sh: the Tailscale library needs a Go toolchain (go on PATH, or GO)" >&2; exit 1; }
command -v xcrun >/dev/null || { echo "build-tsnet-ios.sh: xcrun not found; this script runs on macOS with Xcode" >&2; exit 1; }
[ -d "$GO_DIR" ] || { echo "build-tsnet-ios.sh: no Go sources at $GO_DIR" >&2; exit 1; }

# The library's bytes depend on the compiler: go.mod's toolchain line names the one release
# builds use (same check as upstream crates/tsnet/go/build.sh).
want=$(sed -n 's/^toolchain //p' "$GO_DIR/go.mod")
have=$(GOTOOLCHAIN=local "$GO" env GOVERSION)
[ "$have" = "$want" ] || { echo "build-tsnet-ios.sh: the Tailscale library is built with $want, not $have" >&2; exit 1; }

SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path)
test -n "$SDKROOT" || { echo "build-tsnet-ios.sh: iphoneos SDK not found" >&2; exit 1; }

# cgo needs a C compiler that targets arm64-apple-ios; the stock clang targets the macOS host.
WRAPPER_DIR=$(mktemp -d)
trap 'rm -rf "$WRAPPER_DIR"' EXIT
WRAPPER="$WRAPPER_DIR/clang-ios.sh"
cat > "$WRAPPER" <<WRAPPEREOF
#!/bin/sh
exec xcrun --sdk iphoneos clang --target=arm64-apple-ios -isysroot "$SDKROOT" "\$@"
WRAPPEREOF
chmod +x "$WRAPPER"

mkdir -p "$OUT_DIR"
out=$(cd "$OUT_DIR" && pwd)
cd "$GO_DIR"
tags=$(tr '\n' ' ' < omit-tags.txt)
CGO_ENABLED=1 GOOS=ios GOARCH=arm64 GOTOOLCHAIN=local CC="$WRAPPER" "$GO" build \
    -buildmode=c-archive -trimpath -buildvcs=false -tags "$tags" \
    -ldflags "-s -w -buildid=" -o "$out/libconcord_tsnet.a" .
rm -f "$out/libconcord_tsnet.h"

test -f "$out/libconcord_tsnet.a" || { echo "build-tsnet-ios.sh: archive not produced" >&2; exit 1; }
lipo -info "$out/libconcord_tsnet.a" | grep -q "arm64" || { echo "build-tsnet-ios.sh: archive is not arm64:" >&2; lipo -info "$out/libconcord_tsnet.a" >&2; exit 1; }
ls -lh "$out/libconcord_tsnet.a"
echo "$out/libconcord_tsnet.a"
