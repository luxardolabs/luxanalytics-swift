#!/usr/bin/env bash
# luxios:app-version-tool asset v2 - DO NOT edit this marker line; stage 0 holds this file byte for byte to the pinned luxios. Re-install with `bash $LUXIOS/scripts/install.sh`.
#
# Show, derive or bump the app's marketing version. VERSION is the source of truth (see _version.sh for
# where it is found); the MARKETING_VERSION of the app target and its embedded extensions in the project
# is kept equal to it, as the app carries it (each component with no leading zero: calver's VERSION
# 2027.01.0 is MARKETING_VERSION 2027.1.0), so a plain Xcode build reports the same version the scripts
# stamp. Test targets keep their own values; the scripts' build overrides set every target at build time.
#
#   version.sh show          VERSION, the app's MARKETING_VERSION, the last released tag; exit 1 if they disagree
#   version.sh next          the next version VERSION_SCHEME derives (calver: this month's next MICRO;
#                            monotonic: the last component plus one), above VERSION and the last tag
#   version.sh bump X.Y.Z    write VERSION and the app's MARKETING_VERSION; refused unless X.Y.Z is
#                            strictly greater, per component as a number, than VERSION and the last tag
#                            (App Store Connect rejects a version that is not above the live one)
#
# Facts (the app's Makefile passes them): IOS_PROJECT, IOS_BUNDLE_ID, VERSION_SCHEME, BUILD_NUMBER.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/_version.sh"
cd "$LUX_APP_DIR"
lux_require IOS_PROJECT IOS_BUNDLE_ID

CURRENT="$LUX_VERSION"
LAST="$(lux_last_tag)"

# The next version VERSION_SCHEME derives, above both VERSION and the last released tag.
next_version() {
  local base="$CURRENT" ym new
  if [ -n "$LAST" ] && lux_version_gt "${LAST#v}" "$base"; then base="${LAST#v}"; fi
  if [ "$VERSION_SCHEME" = calver ]; then
    ym="$(date -u +%Y.%m)"
    case "$base" in
      "$ym".*) new="$ym.$(printf '%s\n' "${base##*.}" | awk '{ print $1 + 1 }')" ;;
      *) new="$ym.0" ;;
    esac
  else
    new="$(printf '%s\n' "$base" | awk -F. '{ $NF = $NF + 1; print }' OFS=.)"
  fi
  lux_version_gt "$new" "$base" || { echo "✗ derived $new is not above $base (is the clock behind the last release?)" >&2; return 1; }
  printf '%s\n' "$new"
}

case "${1:-show}" in
  show)
    MV="$(lux_app_marketing_version)" || exit 1
    echo "VERSION            $CURRENT  ($LUX_VERSION_FILE, $VERSION_SCHEME)"
    echo "MARKETING_VERSION  $MV  ($IOS_BUNDLE_ID; VERSION as the app carries it: $LUX_MARKETING_VERSION)"
    echo "build number       $LUX_BUILD  ($BUILD_NUMBER)"
    echo "last tag           ${LAST:-none}"
    echo "next ($VERSION_SCHEME)   $(next_version 2>/dev/null || echo '?')  (bump with \`make version V=<it>\`)"
    [ "$MV" = "$LUX_MARKETING_VERSION" ] || lux_die "MARKETING_VERSION $MV differs from VERSION $CURRENT ($LUX_MARKETING_VERSION as the app carries it): \`make version V=$CURRENT\` resyncs it"
    ;;
  next)
    next_version
    ;;
  bump)
    NEW="${2:-}"
    [ -n "$NEW" ] || lux_die "usage: version.sh bump X.Y.Z"
    if [ "$VERSION_SCHEME" = calver ]; then
      lux_calver_ok "$NEW" || lux_die "VERSION_SCHEME=calver: '$NEW' is not YYYY.0M.MICRO"
    else
      lux_version_ok "$NEW" || lux_die "'$NEW' is not N.N or N.N.N (integers, no leading zero)"
    fi
    NEW_MV="$(lux_marketing "$NEW")"
    [ -f "$(lux_pbxproj)" ] || lux_die "no $(lux_pbxproj): IOS_PROJECT names the app's .xcodeproj"
    # every shipped configuration's value, so `bump <VERSION>` also resyncs an extension that drifted
    MV="$(lux_app_marketing_versions | tr '\n' ' ')"
    # Re-stating the current VERSION is allowed only to resync a MARKETING_VERSION that drifted from it.
    if [ "$NEW" != "$CURRENT" ] || [ "$MV" = "$LUX_MARKETING_VERSION " ]; then
      lux_version_gt "$NEW" "$CURRENT" \
        || lux_die "$NEW is not greater than VERSION $CURRENT (App Store Connect rejects a version that is not above the live one)"
      if [ -n "$LAST" ]; then
        lux_version_gt "$NEW" "${LAST#v}" || lux_die "$NEW is not greater than the last released tag $LAST"
      fi
    fi
    # The pair moves together or not at all: stage both, then write each IN PLACE (through the file, so
    # its mode, owner and any symlink are kept), and put VERSION back if the project cannot be written.
    PBX="$(lux_pbxproj)"
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/luxios-bump.XXXXXX")"
    trap 'rm -rf "$WORK"' EXIT
    lux_render_marketing_version "$NEW_MV" > "$WORK/pbxproj" || lux_die "could not stage $PBX; nothing changed"
    [ "$(lux_app_marketing_versions "$WORK/pbxproj")" = "$NEW_MV" ] \
      || lux_die "the staged project does not carry MARKETING_VERSION $NEW_MV (one set in an .xcconfig is not rewritten: set it there); nothing changed"
    printf '%s\n' "$NEW" > "$WORK/VERSION"
    cat "$PBX" > "$WORK/pbxproj.old" && cat "$LUX_VERSION_FILE" > "$WORK/VERSION.old" \
      || lux_die "could not back up $PBX and $LUX_VERSION_FILE; nothing changed"
    if ! cat "$WORK/VERSION" > "$LUX_VERSION_FILE"; then
      cat "$WORK/VERSION.old" > "$LUX_VERSION_FILE" 2>/dev/null || true
      lux_die "could not write $LUX_VERSION_FILE; nothing changed"
    fi
    if ! cat "$WORK/pbxproj" > "$PBX"; then
      cat "$WORK/pbxproj.old" > "$PBX" 2>/dev/null || true
      cat "$WORK/VERSION.old" > "$LUX_VERSION_FILE" \
        || lux_die "could not write $PBX, and could not put $LUX_VERSION_FILE back: restore it to $CURRENT"
      lux_die "could not write $PBX; $LUX_VERSION_FILE is back at $CURRENT"
    fi
    echo "🟢 VERSION $CURRENT → $NEW, MARKETING_VERSION → $NEW_MV"
    ;;
  *) lux_die "usage: version.sh show | next | bump X.Y.Z" ;;
esac
