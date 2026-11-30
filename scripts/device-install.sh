#!/usr/bin/env bash
# luxios:app-device-install asset v1 - DO NOT edit this marker line; stage 0 holds this file byte for byte to the pinned luxios. Re-install with `bash $LUXIOS/scripts/install.sh`.
#
# Build the app for a PHYSICAL device with the real version pair, prove the built product carries it,
# and install it with devicectl. Xcode's Run button never reads VERSION, so a ⌘R install reports the
# project's MARKETING_VERSION and whatever build number the project has; this is the install that is the
# same app a release uploads.
#
#   device-install.sh                    the first usable device
#   IOS_DEVICE='<name or UDID>' …        that device (wins over the first usable one)
#   LAUNCH=1 …                           launch it after installing
#
# A usable device is one whose devicectl State column is exactly `connected` (current Xcode) or
# `available (paired)` (older Xcode). The column is read, never the line: `unavailable` contains
# "available", and a device can be NAMED "connected".
#
# Signing: automatic, the Mac's Apple Development identity, with -allowProvisioningUpdates.
# Facts (the app's Makefile passes them): IOS_PROJECT, IOS_SCHEME, IOS_BUNDLE_ID, VERSION_SCHEME,
# BUILD_NUMBER. A build phase that stamps the build number must use $LUX_BUILD_NUMBER when it is set.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/_version.sh"
cd "$LUX_APP_DIR"
lux_require IOS_PROJECT IOS_SCHEME IOS_BUNDLE_ID

# name<TAB>identifier<TAB>state per device. Each row is sliced at the columns the HEADER starts, so a
# name with double spaces (or the word "connected" in it) cannot shift the State column. devicectl pads
# by character, so a row whose name holds multibyte characters is shifted right by their extra bytes:
# each row is sliced at the offset (that shift, else none) where every column starts after a space.
DEVICES="$(xcrun devicectl list devices 2>&1 || true)"
ROWS="$(printf '%s\n' "$DEVICES" | LC_ALL=C awk '
  function trim(x) { sub(/^ +/, "", x); sub(/ +$/, "", x); return x }
  function fits(l, d,   k) { for (k = 2; k <= nc; k++) if (substr(l, st[k] + d - 1, 1) != " ") return 0; return 1 }
  function col(l, k, d,   b, e) { b = (k == 1) ? 1 : st[k] + d; e = (k < nc) ? st[k + 1] + d : length(l) + 1; return trim(substr(l, b, e - b)) }
  !hdr { if (index($0, "Identifier") && index($0, "State")) {
           l = $0; p = 1
           while (match(substr(l, p), /[^ ]+/)) { nc++; st[nc] = p + RSTART - 1; w = substr(l, st[nc], RLENGTH)
             if (w == "Name") ni = nc; if (w == "Identifier") ii = nc; if (w == "State") si = nc
             p = st[nc] + RLENGTH }
           hdr = (ni && ii && si) }
         next }
  /^[- ]*$/ { next }
  { t = $0; mb = gsub(/[\200-\277]/, "", t); d = -1
    if (mb > 0 && fits($0, mb)) d = mb; else if (fits($0, 0)) d = 0
    if (d < 0) next
    print col($0, ni, d) "\t" col($0, ii, d) "\t" col($0, si, d) }')"
[ -n "$ROWS" ] || { printf '%s\n' "$DEVICES" >&2; lux_die "no usable device: devicectl listed none (plug one in, unlock it, trust this Mac)"; }

if [ -n "${IOS_DEVICE:-}" ]; then
  PICK="$(printf '%s\n' "$ROWS" | awk -F'\t' -v want="$IOS_DEVICE" '$1 == want || $2 == want { print; exit }')"
  [ -n "$PICK" ] || { printf '%s\n' "$DEVICES" >&2; lux_die "no device named or identified '$IOS_DEVICE' (IOS_DEVICE)"; }
else
  PICK="$(printf '%s\n' "$ROWS" | awk -F'\t' '$3 == "connected" || $3 == "available (paired)" { print; exit }')"
  [ -n "$PICK" ] || { printf '%s\n' "$DEVICES" >&2; lux_die "no usable device (State connected or available (paired)): plug one in, or set IOS_DEVICE"; }
fi
NAME="$(printf '%s\n' "$PICK" | cut -f1)"
UDID="$(printf '%s\n' "$PICK" | cut -f2)"

echo "▶ $IOS_SCHEME v$LUX_MARKETING_VERSION ($LUX_BUILD) → $NAME [$UDID]"
LOG="$(mktemp "${TMPDIR:-/tmp}/luxios-install.XXXXXX")"
trap 'rm -f "$LOG"' EXIT

# xcodebuild's exit code AND its own result line decide (lux_xcode_verdict).
rc=0
lux_xcodebuild "$LOG" -project "$IOS_PROJECT" -scheme "$IOS_SCHEME" -configuration Debug \
  -destination "platform=iOS,id=$UDID" -allowProvisioningUpdates \
  MARKETING_VERSION="$LUX_MARKETING_VERSION" CURRENT_PROJECT_VERSION="$LUX_BUILD" LUX_BUILD_NUMBER="$LUX_BUILD" \
  build || rc=$?
lux_xcode_verdict "$LOG" "$rc" BUILD "nothing was installed"

# Where xcodebuild put the APP target's product (the one carrying IOS_BUNDLE_ID), not a guessed path and
# not an extension's.
APP="$(xcodebuild -project "$IOS_PROJECT" -scheme "$IOS_SCHEME" -configuration Debug \
  -destination "platform=iOS,id=$UDID" -showBuildSettings 2>/dev/null | awk -v id="$IOS_BUNDLE_ID" '
  function done() { if (bid == id && dir != "" && name != "") { print dir "/" name; found = 1; exit } }
  /^Build settings for / { done(); bid = ""; dir = ""; name = ""; next }
  { l = $0; sub(/^[ \t]+/, "", l); k = l; sub(/ = .*/, "", k); v = l; sub(/^[^=]* = /, "", v)
    if (k == "PRODUCT_BUNDLE_IDENTIFIER") bid = v; if (k == "TARGET_BUILD_DIR") dir = v; if (k == "FULL_PRODUCT_NAME") name = v }
  END { if (!found) done() }')"
[ -n "$APP" ] && [ -d "$APP" ] || lux_die "the built product for $IOS_BUNDLE_ID was not found (${APP:-no TARGET_BUILD_DIR for it in -showBuildSettings})"

# The build directory outlives a run, so a product being there proves nothing about THIS build: read
# what it says it is.
plist() { plutil -extract "$1" raw -o - "$APP/Info.plist" 2>/dev/null || echo '?'; }
GOT_V="$(plist CFBundleShortVersionString)"; GOT_B="$(plist CFBundleVersion)"; GOT_ID="$(plist CFBundleIdentifier)"
[ "$GOT_ID" = "$IOS_BUNDLE_ID" ] || lux_die "the built product is $GOT_ID, not $IOS_BUNDLE_ID: refusing to install"
[ "$GOT_V" = "$LUX_MARKETING_VERSION" ] && [ "$GOT_B" = "$LUX_BUILD" ] \
  || lux_die "the built app reports $GOT_V ($GOT_B), expected $LUX_MARKETING_VERSION ($LUX_BUILD): stale artifact, refusing to install (does Info.plist hard-code CFBundleShortVersionString?)"

echo "▶ installing $APP"
xcrun devicectl device install app --device "$UDID" "$APP"
if [ -n "${LAUNCH:-}" ] && [ "${LAUNCH:-}" != 0 ]; then
  echo "▶ launching $IOS_BUNDLE_ID"
  xcrun devicectl device process launch --device "$UDID" "$IOS_BUNDLE_ID"
fi
echo "🟢 $IOS_SCHEME v$LUX_MARKETING_VERSION ($LUX_BUILD) installed on $NAME"
