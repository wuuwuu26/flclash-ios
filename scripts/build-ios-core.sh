#!/bin/bash
# Build the Concord core static library for iOS and stage it where Xcode expects it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONCORD="$ROOT/upstream/FlClash/concord"
STAGE="$ROOT/upstream/FlClash/ios/Concord"
source "$ROOT/env.sh"

cd "$CONCORD"
echo "==> Building Tailscale static archive for iOS"
bash "$ROOT/scripts/build-tsnet-ios.sh"

echo "==> Building libconcord_ios.a"
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_apple_ios="--sysroot=$(xcrun --sdk iphoneos --show-sdk-path) --target=arm64-apple-ios"
cargo build --release --target aarch64-apple-ios -p concord-ios

mkdir -p "$STAGE"
cp -f target/aarch64-apple-ios/release/libconcord_ios.a "$STAGE/libconcord_ios.a"
ls -lh "$STAGE/libconcord_ios.a"
