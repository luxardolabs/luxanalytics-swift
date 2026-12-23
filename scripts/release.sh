#!/usr/bin/env bash
# luxios:app-release asset v7 - DO NOT edit this marker line; stage 0 holds this file byte for byte to the pinned luxios. Re-install with `bash $LUXIOS/scripts/install.sh`.
#
# Archive the app and upload it to App Store Connect (TestFlight) with the VERSION marketing version and
# the declared build number. This PUBLISHES a build: /release runs it at its "ship the artifact" step,
# after the gate, never on its own.
#
# Signing: the Apple ID signed into Xcode (Settings › Accounts, an Admin or Account Holder role) through
# cloud signing, `-allowProvisioningUpdates`. Never a project-scoped App Store Connect API key
# (-authenticationKey*): that key cannot manage signing certificates, so cloud signing fails with
# "No signing certificate iOS Distribution found".
#
# Refuses, before xcodebuild runs: the project's MARKETING_VERSION differing from VERSION (a plain Xcode
# build would report another version than the one uploaded), a released tag above VERSION, and a build
# that could not be rebuilt from its commit or could share its build number with another: uncommitted
# untracked or ignored changes in the app's directory or VERSION (the archive would not be the commit
# its build number names, and the clean upload of that commit later is a duplicate App Store Connect
# refuses), and a HEAD that is not the live tip of the default branch on its remote (a commit count is
# unique only along the published line of history: a side branch, an unpushed commit or a stale
# remote-tracking ref can each share one).
# Refuses, before the upload: an archive whose app, or any bundle embedded in it at any depth, does not report
# VERSION and this build number, and an archive seam-check.sh does not clear: one compiled with DEBUG
# defined (read from the clean archive's own compiler command lines), or one that carries the UI-test
# launch seam's argument.
#
# Facts (the app's Makefile passes them): IOS_PROJECT, IOS_SCHEME, IOS_BUNDLE_ID, IOS_EXPORT_OPTIONS
# (the export options plist, `method` app-store-connect, `destination` upload), VERSION_SCHEME,
# BUILD_NUMBER. A build phase that stamps the build number must use $LUX_BUILD_NUMBER when it is set.
set -euo pipefail
# Byte-wise collation: a `case` range such as [a-z] matches uppercase letters under a UTF-8 locale on
# macOS's bash 3.2, so every tracked file (`git ls-files -v`: `H `) read as assume-unchanged (asset v5).
export LC_ALL=C
LUX_SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
. "$LUX_SCRIPTS/_version.sh"
cd "$LUX_APP_DIR"
lux_require IOS_PROJECT IOS_SCHEME IOS_BUNDLE_ID IOS_EXPORT_OPTIONS
[ -f "$IOS_EXPORT_OPTIONS" ] || lux_die "IOS_EXPORT_OPTIONS names $IOS_EXPORT_OPTIONS, which is not a file in $LUX_APP_DIR"

MV="$(lux_app_marketing_version)" || exit 1
[ "$MV" = "$LUX_MARKETING_VERSION" ] \
  || lux_die "the project's MARKETING_VERSION $MV differs from VERSION $LUX_VERSION ($LUX_MARKETING_VERSION as the app carries it): \`make version V=$LUX_VERSION\` resyncs it"
LAST="$(lux_last_tag)"
if [ -n "$LAST" ] && lux_version_gt "${LAST#v}" "$LUX_VERSION"; then
  lux_die "a released tag $LAST is above VERSION $LUX_VERSION: App Store Connect will reject it; bump with \`make version\`"
fi

# The upload is rebuildable from its commit, and its build number is that commit's alone.
# Every change in the app's directory or VERSION refuses: tracked, untracked AND ignored, because an
# ignored file the build reads (a `Secrets.xcconfig`) is an input the commit does not carry. A TRACKED
# change refuses wherever it is, `Pods/` and `build/` included. Let through, untracked or ignored: the
# per-user and build state that never enters a product (build/, this script's own output, DerivedData/,
# xcuserdata/, *.xcuserstate, .DS_Store). Let through only when IGNORED: the Claude Code hooks' state under .claude/, fastlane's own reports
# (fastlane/report.xml, test_output/, screenshots/), and a package manager's output when the commit
# carries the lockfile it is reproduced from: Pods/ with a committed Podfile.lock that
# Pods/Manifest.lock equals (CocoaPods' own sync check); Carthage/Build/ and Carthage/Checkouts/ with a
# committed Cartfile.resolved that every Carthage/Build/.<name>.version names (Carthage's record of
# what it built) and every checkout is at (lux_carthage_why); SwiftPM's .build/, SourcePackages/ and .swiftpm/ with the APP's own committed
# Package.resolved ($IOS_PROJECT/project.xcworkspace/xcshareddata/swiftpm/, a workspace's in the app's
# directory, or the app's own Package.swift's), never another package's.
# Through asset v4 the allowance was an `:(exclude)` pathspec, which hid every change under it, a
# tracked edit in Pods/ included, and any Package.resolved anywhere unlocked SwiftPM's output.
# Stated limit: the lockfiles prove which versions were fetched and built, not that nobody edited the
# fetched sources since (a hand-edited file in an ignored Pods/, or in a Carthage checkout at its
# resolved revision, passes); a clean `pod install` / `carthage bootstrap` before a release is what makes them the lockfile's.
PFX="$(git rev-parse --show-prefix)" || lux_die "git rev-parse failed in $LUX_APP_DIR"
WHY=""
PM=""  # the app-relative directories whose IGNORED files pass
lux_tracked() { [ -n "$(git ls-files -- "$1")" ]; }
if [ -d Pods ]; then
  if ! lux_tracked Podfile.lock; then
    WHY="$WHY  Pods/ is not reproducible from the commit: no committed Podfile.lock
"
  elif ! cmp -s Podfile.lock Pods/Manifest.lock; then
    WHY="$WHY  Pods/ is out of sync with the committed Podfile.lock (Pods/Manifest.lock differs): run \`pod install\`
"
  else
    PM="$PM Pods"
  fi
fi
# Why Carthage/ is not what Cartfile.resolved resolves, or nothing. Each dependency it resolves
# (`github|git|binary "<source>" "<version>"`, named by the source's last component):
# - with Carthage/Build/, must have a `.<name>.version` whose commitish is that version, and every
#   `.<name>.version` must be one of them;
# - with Carthage/Checkouts/<name>, the checkout must be at that version: a git checkout's HEAD has it
#   as an exact tag, or is that commit; a checkout that is not a git work tree is accepted only beside
#   a matching `.<name>.version` (Carthage writes no record of a bare checkout's revision). Every
#   Carthage/Checkouts/<name> must be one of them. Through round 2 a checkout at any revision passed.
lux_carthage_why() {
  local resolved f name want got c head
  resolved="$(LC_ALL=C awk '$1 ~ /^(github|git|binary)$/ && NF >= 3 {
      s = $2; v = $3; gsub(/"/, "", s); gsub(/"/, "", v); sub(/\/+$/, "", s); sub(/\.(git|json)$/, "", s)
      n = s; sub(/.*[\/:]/, "", n); print n " " v }' Cartfile.resolved)"
  while read -r name want; do
    [ -n "$name" ] || continue
    f="Carthage/Build/.$name.version"; got=""
    if [ -f "$f" ]; then got="$(sed -n -E 's/.*"commitish"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' "$f" | head -n 1)"; fi
    if [ -d Carthage/Build ]; then
      if [ ! -f "$f" ]; then echo "  Carthage/Build/ was not built from the committed Cartfile.resolved: no $f for $name $want (carthage bootstrap)"
      elif [ "$got" != "$want" ]; then echo "  Carthage/Build/ was built from $name ${got:-<unreadable>}, but the committed Cartfile.resolved resolves $want (carthage bootstrap)"; fi
    fi
    c="Carthage/Checkouts/$name"
    [ -d "$c" ] || continue
    if [ -e "$c/.git" ]; then
      head="$(git -C "$c" rev-parse -q --verify HEAD 2>/dev/null || true)"
      if [ -z "$head" ]; then echo "  $c has no commit checked out: cannot tell it is $name $want (carthage bootstrap)"
      elif ! { [ "$head" = "$want" ] || { [ "${#want}" -ge 7 ] && [ "${head#"$want"}" != "$head" ]; } \
               || git -C "$c" tag --points-at HEAD 2>/dev/null | grep -qxF -- "$want"; }; then
        echo "  $c is at $(git -C "$c" describe --tags --exact-match HEAD 2>/dev/null || printf '%.10s' "$head"), but the committed Cartfile.resolved resolves $name $want (carthage bootstrap)"
      fi
    elif [ "$got" != "$want" ]; then
      echo "  $c is not a git checkout and no Carthage/Build/.$name.version names $want: cannot tell it is $name $want (carthage bootstrap)"
    fi
  done <<RESOLVED
$resolved
RESOLVED
  for f in Carthage/Build/.*.version; do
    [ -f "$f" ] || continue
    name="${f#Carthage/Build/.}"; name="${name%.version}"
    printf '%s\n' "$resolved" | grep -q "^$name " \
      || echo "  Carthage/Build/ holds $name ($f), which the committed Cartfile.resolved does not resolve (carthage bootstrap)"
  done
  for c in Carthage/Checkouts/*; do
    [ -d "$c" ] || continue
    name="${c#Carthage/Checkouts/}"
    printf '%s\n' "$resolved" | grep -q "^$name " \
      || echo "  $c is a checkout the committed Cartfile.resolved does not resolve (carthage bootstrap)"
  done
}
if [ -d Carthage/Build ] || [ -d Carthage/Checkouts ]; then
  if ! lux_tracked Cartfile.resolved; then
    WHY="$WHY  Carthage/ is not reproducible from the commit: no committed Cartfile.resolved
"
  else
    why=""
    why="$(lux_carthage_why)"
    if [ -n "$why" ]; then WHY="$WHY$why
"
    else PM="$PM Carthage/Build Carthage/Checkouts"; fi
  fi
fi
SPM=""
for d in .build SourcePackages .swiftpm; do [ -d "$d" ] && SPM="$SPM $d"; done
if [ -n "$SPM" ]; then
  LOCK=""
  for p in "$IOS_PROJECT/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" ./*.xcworkspace/xcshareddata/swiftpm/Package.resolved; do
    [ -f "$p" ] && lux_tracked "$p" && LOCK="$p" && break
  done
  [ -z "$LOCK" ] && lux_tracked Package.swift && lux_tracked Package.resolved && LOCK=Package.resolved
  if [ -n "$LOCK" ]; then PM="$PM$SPM"
  else WHY="$WHY  SwiftPM's${SPM} not reproducible from the commit: no committed Package.resolved of the app's own ($IOS_PROJECT/project.xcworkspace/xcshareddata/swiftpm/, its workspace's, or its Package.swift's)
"; fi
fi
# Whether `git status`'s entry $1 (its two status letters) for the app-relative path $2 passes.
lux_passes() {
  case "$1" in "!!" | "??") ;; *) return 1 ;; esac
  case "$2" in
    build/* | DerivedData/* | xcuserdata/* | */xcuserdata/* | *.xcuserstate | .DS_Store | */.DS_Store) return 0 ;;
  esac
  [ "$1" = "!!" ] || return 1
  # The Claude Code hooks' own gitignored state (.claude/.hooks-heartbeat, .luxpm-*.json and .lock,
  # .session-commits.json, hooks/__pycache__/, scheduled_tasks.lock, settings.local.json): xcodebuild reads
  # none of it. Only an IGNORED entry passes; a tracked or untracked file there is judged as any other.
  case "$2" in .claude/*) return 0 ;; esac
  case "$2" in fastlane/report.xml | fastlane/test_output/* | fastlane/screenshots/*) return 0 ;; esac
  for d in $PM; do case "$2" in "$d"/*) return 0 ;; esac; done
  return 1
}
ST="$(mktemp "${TMPDIR:-/tmp}/luxios-status.XXXXXX")"
# Every way a tracked file can differ without `git status` saying so is switched off: the fsmonitor and
# untracked caches, and a submodule's ignore setting (.gitmodules `ignore=dirty|all`,
# diff.ignoreSubmodules). A file marked skip-worktree or assume-unchanged (`git ls-files -v`: `S` or a
# lowercase tag, matched byte-wise) is one git no longer compares at all, so it refuses whatever its content. Through
# round 2 each of these uploaded an edit under the commit's build number.
git -c core.fsmonitor=false -c core.untrackedCache=false status --porcelain -z --untracked-files=all \
  --ignored=traditional --ignore-submodules=none -- . "$LUX_VERSION_FILE" > "$ST" \
  || { rm -f "$ST"; lux_die "git status failed in $LUX_APP_DIR: cannot tell whether the tree is the commit being released"; }
DIRTY=""
HIDDEN="$(git ls-files -v -- . "$LUX_VERSION_FILE")" \
  || { rm -f "$ST"; lux_die "git ls-files failed in $LUX_APP_DIR: cannot tell whether the tree is the commit being released"; }
while IFS= read -r e; do
  case "$e" in
    "S "*) DIRTY="$DIRTY S ${e#* } (skip-worktree: git does not compare it; git update-index --no-skip-worktree)
" ;;
    [abcdefghijklmnopqrstuvwxyz]" "*) DIRTY="$DIRTY ${e%% *} ${e#* } (assume-unchanged: git does not compare it; git update-index --no-assume-unchanged)
" ;;
  esac
done <<LSFILES
$HIDDEN
LSFILES
while IFS= read -r -d '' e; do
  xy="${e:0:2}"; p="${e:3}"
  case "$xy" in R* | C*) IFS= read -r -d '' _ || true ;; esac  # a rename's or copy's source path follows
  case "$p" in "$PFX"*) lux_passes "$xy" "${p#"$PFX"}" && continue ;; esac
  DIRTY="$DIRTY$xy $p
"
done < "$ST"
rm -f "$ST"
# Inside every checked-out submodule, at any depth, the same question: git status in the submodule
# itself (its own .gitignore, its own nested submodules' `ignore =`), the same allowances, by the
# app-relative path. Through round 3 a nested submodule's edit under the vendored submodule's own
# `ignore = all`, and an ignored file inside a submodule (Vendor/SDK/Secrets.xcconfig), uploaded.
# A gitlink (mode 160000) that is not checked out is no submodule git status can see into: its
# directory must be empty. Files copied into one (a zip of the SDK) are read by the build and are in no
# commit; through round 4 they uploaded.
while IFS= read -r g; do
  [ -n "$g" ] || continue
  if [ -d "$g" ] && [ ! -e "$g/.git" ] && [ -n "$(ls -A "$g" 2>/dev/null)" ]; then
    DIRTY="$DIRTY!! $g/ (files in a submodule that is not checked out: no commit carries them; git submodule update --init, or empty it)
"
  fi
done <<GITLINKS
$(git -c core.quotePath=false ls-files -s -- . | awk '$1 == "160000" { sub(/^[^\t]*\t/, ""); print }'
  git submodule --quiet foreach --recursive 'git -c core.quotePath=false ls-files -s | awk -v p="$displaypath" '"'"'$1 == "160000" { sub(/^[^\t]*\t/, ""); print p "/" $0 }'"'"'' 2>/dev/null)
GITLINKS
SUBS="$(git submodule --quiet foreach --recursive 'printf "%s\n" "$displaypath"' 2>/dev/null)" \
  || lux_die "git submodule foreach failed in $LUX_APP_DIR: cannot tell whether the submodules are the commit being released"
while IFS= read -r sub; do
  case "$sub" in "" | ../*) continue ;; esac
  ST="$(mktemp "${TMPDIR:-/tmp}/luxios-status.XXXXXX")"
  git -C "$sub" -c core.fsmonitor=false -c core.untrackedCache=false status --porcelain -z --untracked-files=all \
    --ignored=traditional --ignore-submodules=none > "$ST" \
    || { rm -f "$ST"; lux_die "git status failed in the submodule $sub: cannot tell whether it is the commit being released"; }
  while IFS= read -r -d '' e; do
    xy="${e:0:2}"; p="${e:3}"
    case "$xy" in R* | C*) IFS= read -r -d '' _ || true ;; esac
    lux_passes "$xy" "$sub/$p" && continue
    DIRTY="$DIRTY$xy $sub/$p
"
  done < "$ST"
  rm -f "$ST"
  while IFS= read -r e; do
    case "$e" in "S "* | [abcdefghijklmnopqrstuvwxyz]" "*) DIRTY="$DIRTY ${e%% *} $sub/${e#* } (marked skip-worktree or assume-unchanged in the submodule)
" ;; esac
  done <<LSFILES
$(git -C "$sub" ls-files -v)
LSFILES
done <<SUBMODULES
$SUBS
SUBMODULES
[ -z "$DIRTY" ] && [ -z "$WHY" ] || lux_die "uncommitted, untracked or ignored files, so the upload would not be the commit its build number $LUX_BUILD names (\`!!\` is ignored: a build input the commit lacks; pass a secret from outside the app's directory, e.g. XCODE_XCCONFIG_FILE=<a file elsewhere>):
${WHY}$(printf '%s' "$DIRTY" | head -20)$([ "$(printf '%s' "$DIRTY" | wc -l)" -gt 20 ] && printf '\n  …')
  commit, move or remove them, and re-run"

# HEAD must be the LIVE tip of the default branch on its remote: the build number is HEAD's commit
# count, and it is unique only along the published default branch. A local remote-tracking ref can be
# stale and a HEAD can be unpushed, so the remote is asked (`git ls-remote`), never assumed to be
# origin: the default branch's own `branch.<default>.remote`. A detached HEAD exactly at that tip is
# that commit, and releases.
DEFAULT=""
for r in $(git remote); do
  d="$(git symbolic-ref -q --short "refs/remotes/$r/HEAD" 2>/dev/null || true)"
  [ -n "$d" ] && DEFAULT="${d#"$r"/}" && break
done
if [ -z "$DEFAULT" ]; then
  for b in main master; do git show-ref -q --verify "refs/heads/$b" && DEFAULT="${DEFAULT:+$DEFAULT }$b"; done
fi
case "$DEFAULT" in
  "" | *" "*) lux_die "cannot tell the default branch (no <remote>/HEAD${DEFAULT:+, and both $DEFAULT exist}): \`git remote set-head <remote> --auto\`" ;;
esac
REMOTE="$(git config --get "branch.$DEFAULT.remote" || true)"
UPSTREAM="$(git config --get "branch.$DEFAULT.merge" || true)"
[ -n "$REMOTE" ] && [ -n "$UPSTREAM" ] \
  || lux_die "$DEFAULT has no upstream (branch.$DEFAULT.remote): push it with \`git push -u <remote> $DEFAULT\`, then re-run"
# `|| TIP=""`: under set -e a failed ls-remote in the assignment exits silently, before the reason
TIP="$(git ls-remote "$REMOTE" "$UPSTREAM" 2>/dev/null | awk 'NR == 1 { print $1 }')" || TIP=""
[ -n "$TIP" ] || lux_die "cannot read $UPSTREAM from $REMOTE (git ls-remote): the build number cannot be checked against what is published"
HEAD_SHA="$(git rev-parse HEAD)"
[ "$HEAD_SHA" = "$TIP" ] \
  || lux_die "HEAD ($(printf '%.10s' "$HEAD_SHA")) is not $REMOTE's $DEFAULT ($(printf '%.10s' "$TIP")): build number $LUX_BUILD would name a commit that is not the published one (push or pull, then re-run)"

ARCHIVE="build/$IOS_SCHEME.xcarchive"
LOG="$(mktemp "${TMPDIR:-/tmp}/luxios-release.XXXXXX")"
trap 'rm -f "$LOG"' EXIT
rm -rf "$ARCHIVE"

echo "▶ $IOS_SCHEME v$LUX_MARKETING_VERSION ($LUX_BUILD): archiving (a clean Release build, generic/platform=iOS)…"
rc=0
lux_xcodebuild "$LOG" -project "$IOS_PROJECT" -scheme "$IOS_SCHEME" -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" -allowProvisioningUpdates \
  MARKETING_VERSION="$LUX_MARKETING_VERSION" CURRENT_PROJECT_VERSION="$LUX_BUILD" LUX_BUILD_NUMBER="$LUX_BUILD" \
  clean archive || rc=$?
lux_xcode_verdict "$LOG" "$rc" ARCHIVE "nothing was uploaded"
# the clean build's log holds every compiler command the archive ran: seam-check reads DEBUG from them
bash "$LUX_SCRIPTS/seam-check.sh" "$ARCHIVE" "$LOG" || exit 1

APP=""
for a in "$ARCHIVE/Products/Applications/"*.app; do
  [ -d "$a" ] || continue
  [ -z "$APP" ] || lux_die "more than one app in $ARCHIVE/Products/Applications"
  APP="$a"
done
[ -n "$APP" ] || lux_die "no app in $ARCHIVE/Products/Applications"
plist() { plutil -extract "$1" raw -o - "$APP/Info.plist" 2>/dev/null || echo '?'; }
GOT_V="$(plist CFBundleShortVersionString)"; GOT_B="$(plist CFBundleVersion)"; GOT_ID="$(plist CFBundleIdentifier)"
[ "$GOT_ID" = "$IOS_BUNDLE_ID" ] || lux_die "the archived app is $GOT_ID, not $IOS_BUNDLE_ID: refusing to upload"
[ "$GOT_V" = "$LUX_MARKETING_VERSION" ] && [ "$GOT_B" = "$LUX_BUILD" ] \
  || lux_die "the archived app reports $GOT_V ($GOT_B), expected $LUX_MARKETING_VERSION ($LUX_BUILD): stale artifact, refusing to upload"
# every bundle embedded at any depth (PlugIns/, Extensions/, AppClips/, Watch/ and a watch app's own
# PlugIns): App Store Connect requires each to carry the app's version and build
EMBEDDED="$(find "$APP" -mindepth 1 \( -name '*.app' -o -name '*.appex' \) -type d)"
while IFS= read -r x; do
  [ -n "$x" ] || continue
  XV="$(plutil -extract CFBundleShortVersionString raw -o - "$x/Info.plist" 2>/dev/null || echo '?')"
  XB="$(plutil -extract CFBundleVersion raw -o - "$x/Info.plist" 2>/dev/null || echo '?')"
  [ "$XV" = "$LUX_MARKETING_VERSION" ] && [ "$XB" = "$LUX_BUILD" ] \
    || lux_die "the embedded bundle ${x#"$APP"/} reports $XV ($XB), expected $LUX_MARKETING_VERSION ($LUX_BUILD): refusing to upload (does its Info.plist hard-code a version?)"
done <<BUNDLES
$EMBEDDED
BUNDLES

echo "▶ exporting + uploading to App Store Connect (the Xcode account, not an API key)…"
rc=0
lux_xcodebuild "$LOG" -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$IOS_EXPORT_OPTIONS" \
  -exportPath build/export -allowProvisioningUpdates || rc=$?
lux_xcode_verdict "$LOG" "$rc" EXPORT "the build was NOT uploaded"

echo "🟢 uploaded $IOS_SCHEME v$LUX_MARKETING_VERSION ($LUX_BUILD); App Store Connect processes it in ~5-30 min"
