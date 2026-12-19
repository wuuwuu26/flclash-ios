#!/bin/bash
# Build the iOS FlClash app (with the real Concord core) from this checkout.
#
# Requires macOS + Xcode + the toolchains under /Users/dwyane/fl-toolchain.
# Produces: upstream/FlClash/build/FlClash-ios.ipa
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJ="$ROOT/upstream/FlClash"
source "$ROOT/env.sh"

echo "==> 1/4 Build the Concord core for iOS (aarch64-apple-ios)"
cd "$ROOT"
bash "$ROOT/scripts/build-ios-core.sh"

echo "==> 2/4 Build the Flutter app"
cd "$PROJ"
flutter build ios --release --no-codesign --dart-define=APP_ENV=stable

echo "==> 3/4 Ad-hoc sign with entitlements (for re-signing)"
bash "$ROOT/scripts/adhoc-sign.sh" build/ios/iphoneos/Runner.app build/FlClash-ios.ipa

echo "==> 4/4 Done"
ls -lh "$PROJ/build/FlClash-ios.ipa"
