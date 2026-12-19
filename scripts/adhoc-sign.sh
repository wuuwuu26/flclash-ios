#!/bin/bash
# Ad-hoc sign the built .app with entitlements and export an unsigned-ish IPA.
#
# Why ad-hoc with entitlements: re-signers (SideStore / AltStore / zsign / SideKite)
# preserve the entitlements embedded in the ad-hoc signature. A completely unsigned
# binary carries none, so installd would reject the PacketTunnel extension.
#
# The team id here is a placeholder: a re-signer rewrites team + bundle identifiers
# from the provisioning profile it signs with.
set -euo pipefail

APP="${1:-build/ios/iphoneos/Runner.app}"
OUT="${2:-build/FlClash-ios.ipa}"
TEAM="${TEAM_ID:-UNKNOWN000}"
APP_ID="com.follow.clash.ios"
TUNNEL_ID="${APP_ID}.PacketTunnel"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../upstream/FlClash" && pwd)"
cd "$ROOT"

# The APP path is relative to the Flutter project root.
if [[ "$APP" != /* ]]; then
  APP="$ROOT/$APP"
fi
if [[ "$OUT" != /* ]]; then
  OUT="$ROOT/$OUT"
fi

expand_entitlements() {
  local src="$1" bundle_id="$2" out="$3"
  python3 - "$src" "$TEAM" "$bundle_id" "$out" <<'PYEOF'
import plistlib, sys
src, team, bid, out = sys.argv[1:5]
with open(src, 'rb') as f:
    d = plistlib.load(f)
d['application-identifier'] = f'{team}.{bid}'
d['com.apple.developer.team-identifier'] = team
with open(out, 'wb') as f:
    plistlib.dump(d, f)
PYEOF
}

TMPDIR="$(mktemp -d)"
trap "rm -rf $TMPDIR" EXIT

APP_ENT="$TMPDIR/app.entitlements"
TUNNEL_ENT="$TMPDIR/tunnel.entitlements"
expand_entitlements "ios/Runner/Runner.entitlements" "$APP_ID" "$APP_ENT"
expand_entitlements "ios/PacketTunnel/PacketTunnel.entitlements" "$TUNNEL_ID" "$TUNNEL_ENT"

# 1. Generic deep ad-hoc sign (no entitlements) so every embedded binary is signed.
codesign --force --deep --sign - --timestamp=none "$APP"

# 2. Per-bundle ad-hoc sign with entitlements: extension first, then the app.
codesign --force --sign - --timestamp=none --generate-entitlement-der \
  --entitlements "$TUNNEL_ENT" "$APP/PlugIns/PacketTunnel.appex"
codesign --force --sign - --timestamp=none --generate-entitlement-der \
  --entitlements "$APP_ENT" "$APP"

echo "--- PacketTunnel entitlements ---"
codesign -d --entitlements - "$APP/PlugIns/PacketTunnel.appex" 2>&1 | head -40
echo "--- App entitlements ---"
codesign -d --entitlements - "$APP" 2>&1 | head -40

# 3. Export IPA.
PAYLOAD="$TMPDIR/Payload"
mkdir -p "$PAYLOAD"
cp -R "$APP" "$PAYLOAD/"
(cd "$TMPDIR" && zip -q -r "$OUT" Payload)
echo "IPA: $OUT ($(du -h "$OUT" | cut -f1))"
