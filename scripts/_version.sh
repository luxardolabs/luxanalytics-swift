#!/usr/bin/env bash
# luxios:app-version asset v4 - DO NOT edit this marker line; stage 0 holds this file byte for byte to the pinned luxios. Re-install with `bash $LUXIOS/scripts/install.sh`.
#
# The app's version pair, in ONE place. SOURCED by version.sh, device-install.sh and release.sh, so a
# device install, a TestFlight upload and `make version` can never disagree about what the app is.
#
#   . "$(dirname "$0")/_version.sh"
#
# Facts, declared in the app's Makefile and passed by its targets (never a default):
#   VERSION_SCHEME  calver     the fleet's YYYY.0M.MICRO in VERSION and the tags, for an app not yet
#                              live above it; stamped into the app without the month's zero (below)
#                   monotonic  N.N.N, rising by one, for an app already live above CalVer
#   BUILD_NUMBER    commit-count  `git rev-list --count HEAD`
#                   datestamp     YYYYMMDD.HHMM in UTC, for an app whose existing builds are datestamps
#                                 (a commit count would go BACKWARDS under them)
#
# Sets and exports:
#   LUX_APP_DIR            the app's directory (this file's parent's parent); the scripts cd here
#   LUX_VERSION_FILE       the VERSION file: the app directory's, else the repo root's
#   LUX_VERSION            that file, verbatim (what VERSION, the tags and VERSION_SCHEME speak)
#   LUX_MARKETING_VERSION  the same version as the app carries it (MARKETING_VERSION, and so
#                          CFBundleShortVersionString): each component an integer with no leading zero,
#                          so a calver 2027.01.0 is stamped 2027.1.0. Through app-version v1 it was the
#                          file verbatim, and lux_version_ok, the form App Store Connect reads, refused
#                          what calver stamped from January to September.
#   LUX_BUILD              the build number, per BUILD_NUMBER
# and defines the helpers the scripts share (lux_* below).

lux_die() { echo "✗ $*" >&2; exit 1; }

# N.N or N.N.N, integers with no leading zero: what App Store Connect accepts as
# CFBundleShortVersionString, written the one way it reads them (it reads 04321 as 4321).
lux_version_ok() { printf '%s\n' "$1" | grep -Eq '^(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){1,2}$'; }

# YYYY.0M.MICRO: the month alone is zero-padded.
lux_calver_ok() { printf '%s\n' "$1" | grep -Eq '^[1-9][0-9]{3}\.(0[1-9]|1[0-2])\.(0|[1-9][0-9]*)$'; }

# $1 as the app carries it: every dot-separated component an integer with no leading zero (2027.01.0 ->
# 2027.1.0). App Store Connect compares the components as numbers, so the two name one version.
lux_marketing() { printf '%s\n' "$1" | awk -F. '{ for (i = 1; i <= NF; i++) { sub(/^0+/, "", $i); if ($i == "") $i = 0 } print }' OFS=.; }

# A version as VERSION_SCHEME writes it.
lux_scheme_ok() { if [ "$VERSION_SCHEME" = calver ]; then lux_calver_ok "$1"; else lux_version_ok "$1"; fi; }

# Run xcodebuild with its output shown and logged to $1; return xcodebuild's OWN exit code (a `| tee`
# would otherwise report tee's).
lux_xcodebuild() {
  local log="$1" rc
  shift
  set +e
  xcodebuild "$@" 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  set -e
  return "$rc"
}

# The verdict on an xcodebuild run: exit 0, AND its own result line (`** BUILD SUCCEEDED **`, which
# current Xcode follows with ` [12.3 sec]`), AND no FAILED result line. xcodebuild has exited 0 on a
# build that did nothing, and non-zero after printing SUCCEEDED for an earlier action.
#   lux_xcode_verdict <log> <exit> <BUILD|ARCHIVE|EXPORT> [what that means]
lux_xcode_verdict() {
  local what="${4:-}"
  [ "$2" = 0 ] || lux_die "xcodebuild exited $2: $3 treated as FAILED${what:+; $what}"
  if grep -Eq '^\*\* [A-Z ]+ FAILED \*\*' "$1"; then
    lux_die "the log has a FAILED result line, not '** $3 SUCCEEDED **': treated as FAILED${what:+; $what}"
  fi
  grep -Eq "^\*\* $3 SUCCEEDED \*\*( \[[0-9.]+ sec\])?\$" "$1" \
    || lux_die "no '** $3 SUCCEEDED **' result line in the log: treated as FAILED${what:+; $what}"
}

# Exit 0 when $1 > $2, comparing each dot-separated component as a NUMBER (a missing one is 0), the way
# App Store Connect compares marketing versions: 4321.0.10 > 4321.0.9, and 2026.10.0 < 4321.0.2.
lux_version_gt() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    na = split(a, x, "."); nb = split(b, y, "."); n = (na > nb) ? na : nb
    for (i = 1; i <= n; i++) { p = (i <= na) ? x[i] + 0 : 0; q = (i <= nb) ? y[i] + 0 : 0
      if (p > q) exit 0; if (p < q) exit 1 }
    exit 1 }'
}

# The highest released tag (vX.Y.Z, or a grandfathered bare X.Y.Z), by numeric compare; empty if none.
lux_last_tag() {
  local t best="" bestv=""
  for t in $(git -C "$LUX_APP_DIR" tag -l 2>/dev/null); do
    # any numeric tag counts, however it was written: it was released
    printf '%s\n' "${t#v}" | grep -Eq '^[0-9]+(\.[0-9]+){1,2}$' || continue
    if [ -z "$bestv" ] || lux_version_gt "${t#v}" "$bestv"; then best="$t"; bestv="${t#v}"; fi
  done
  printf '%s\n' "$best"
}

lux_pbxproj() { printf '%s\n' "$LUX_APP_DIR/$IOS_PROJECT/project.pbxproj"; }

# What the app ships, decided by each build configuration's TARGET, never by its bundle id: a
# configuration ships when its target's productType is an application (an app, a watch app, an App
# Clip) or an extension (app-extension*, watchkit*-extension, tv-app-extension, extensionkit-extension),
# or when it sets WRAPPER_EXTENSION to app or appex (which then decides alone); and its
# PRODUCT_BUNDLE_IDENTIFIER is IOS_BUNDLE_ID (the app) or extends it (`IOS_BUNDLE_ID.<name>`: Apple
# requires an embedded bundle's id to extend the app's). A test bundle (bundle.unit-test,
# bundle.ui-testing, with or without a host), a framework or a library is never shipped, whatever its id.
# Through app-version v3 the id decided (with TEST_HOST and a `Tests` suffix as the only exceptions), so
# a host-less `com.example.app.AppSpecs` or an embedded `com.example.app.Kit` framework had to carry the
# app's MARKETING_VERSION. The first pass reads the whole project (targets, configuration lists, every
# configuration's settings, file references and the groups they sit in, which Xcode writes in no order
# that a single pass could use); a second pass, where one is needed, rewrites the configurations.
_LUX_SHIPPED_AWK='
  function val(l, k) { l = substr(l, length(k) + 1); sub(/;[ \t]*$/, "", l); gsub(/"/, "", l); return l }
  function shiptype(t) {
    return t ~ /^com\.apple\.product-type\.(application|app-extension|watchkit2?-extension|tv-app-extension|extensionkit-extension)([.]|$)/ }
  function ships(c, b, w) {
    if (w != "") { if (w != "app" && w != "appex") return 0 }
    else if (!shiptype(ty[lt[cl[c]]])) return 0
    return b == id || index(b, id ".") == 1 }
  function shipped(c, b) { return ships(c, b, wrap) }
  function kids(l,  v) { v = l; sub(/[ \t,].*/, "", v); gsub(/"/, "", v); return v }
  # a file reference'"'"'s path relative to the project'"'"'s directory (SOURCE_ROOT), through its groups
  function fpath(f,  p, g, n) { p = fp[f]; if (p == "") return ""
    if (ft[f] == "SOURCE_ROOT") return p; if (ft[f] != "<group>" && ft[f] != "") return "\001"
    for (g = up[f]; g != "" && n < 64; g = up[g]) { n++
      if (gp[g] != "") p = gp[g] "/" p
      if (gt[g] == "SOURCE_ROOT") break; if (gt[g] != "<group>" && gt[g] != "") return "\001" }
    return p }
  # a group'"'"'s own path relative to the project'"'"'s directory, through its parents
  function gpath(g,  p, n) { p = ""
    for (; g != "" && n < 64; g = up[g]) { n++
      if (gp[g] != "") p = (p == "") ? gp[g] : gp[g] "/" p
      if (gt[g] == "SOURCE_ROOT") break; if (gt[g] != "<group>" && gt[g] != "") return "\001" }
    return p }
  # the .xcconfig a configuration is based on, relative to the project'"'"'s directory ("" for none)
  function xcpath(c,  g) { if (cb[c] != "") return fpath(cb[c]) "\002"
    if (ca[c] != "" && car[c] != "") { g = gpath(ca[c]); return ((g == "") ? car[c] : g "/" car[c]) "\002" }
    return "" }
  { l = $0; sub(/^[ \t]+/, "", l) }
  l ~ /^[A-Za-z0-9_"]+ (\/\*[^*]*\*\/ )?= \{$/ { last = l; sub(/ .*/, "", last); gsub(/"/, "", last) }
  FNR == NR {
    if (l ~ /^isa = /) { kind = ""; inl = 0; obj = last
      if (l == "isa = PBXNativeTarget;") kind = "t"
      if (l == "isa = XCConfigurationList;") kind = "l"
      if (l == "isa = PBXProject;") kind = "p"
      if (l == "isa = XCBuildConfiguration;") kind = "c"
      if (l == "isa = PBXGroup;" || l == "isa = PBXVariantGroup;" || l == "isa = PBXFileSystemSynchronizedRootGroup;") kind = "g"
      if (l == "isa = PBXFileReference;") kind = "f" }
    if (l ~ /= \{isa = PBXFileReference;/) { f = l; sub(/[ \t].*/, "", f); gsub(/"/, "", f)
      if (match(l, /[ \t;{]path = [^;]*;/)) { p = substr(l, RSTART + 8, RLENGTH - 9); gsub(/"/, "", p); fp[f] = p }
      if (match(l, /sourceTree = [^;]*;/)) { p = substr(l, RSTART + 13, RLENGTH - 14); gsub(/"/, "", p); ft[f] = p } }
    if (kind == "t" && index(l, "buildConfigurationList = ") == 1) { v = val(l, "buildConfigurationList = "); sub(/[ \t].*/, "", v); lt[v] = obj }
    if (kind == "t" && index(l, "productType = ") == 1) ty[obj] = val(l, "productType = ")
    if (kind == "p" && index(l, "buildConfigurationList = ") == 1) { projl = val(l, "buildConfigurationList = "); sub(/[ \t].*/, "", projl) }
    if (kind == "l" && inl && l ~ /^\)/) inl = 0
    else if (kind == "l" && inl) cl[kids(l)] = obj
    if (kind == "l" && l ~ /^buildConfigurations = \($/) inl = 1
    if (kind == "g" && inl && l ~ /^\)/) inl = 0
    else if (kind == "g" && inl) up[kids(l)] = obj
    if (kind == "g" && l ~ /^children = \($/) inl = 1
    if (kind == "g" && index(l, "path = ") == 1) gp[obj] = val(l, "path = ")
    if (kind == "g" && index(l, "sourceTree = ") == 1) gt[obj] = val(l, "sourceTree = ")
    if (kind == "f" && index(l, "path = ") == 1) fp[obj] = val(l, "path = ")
    if (kind == "f" && index(l, "sourceTree = ") == 1) ft[obj] = val(l, "sourceTree = ")
    if (kind == "c" && l ~ /^buildSettings = \{/) { pin = 1; next }
    if (kind == "c" && pin && l ~ /^\};/) { pin = 0; next }
    if (kind == "c" && pin && l ~ / = /) { k = l; sub(/ = .*/, "", k); gsub(/"/, "", k); v = l; sub(/^[^=]*[^ ] = /, "", v); sub(/;[ \t]*$/, "", v)
      if (v ~ /^".*"$/) v = substr(v, 2, length(v) - 2)
      cs[obj] = cs[obj] k "\037" v "\n"
      if (k == "PRODUCT_BUNDLE_IDENTIFIER") cbid[obj] = v
      if (k == "WRAPPER_EXTENSION") cwrap[obj] = v
      if (k == "MARKETING_VERSION") cmv[obj] = v
      if (k ~ /^MARKETING_VERSION\[.*sdk=iphoneos/) cdev[obj] = v
      cfgs[obj] = 1 }
    if (kind == "c" && !pin) { cfgs[obj] = 1
      if (index(l, "baseConfigurationReference = ") == 1) { v = val(l, "baseConfigurationReference = "); sub(/[ \t].*/, "", v); cb[obj] = v }
      # Xcode 16 synchronized folders: a PBXFileSystemSynchronizedRootGroup and a path inside it
      if (index(l, "baseConfigurationReferenceAnchor = ") == 1) { v = val(l, "baseConfigurationReferenceAnchor = "); sub(/[ \t].*/, "", v); ca[obj] = v }
      if (index(l, "baseConfigurationReferenceRelativePath = ") == 1) car[obj] = val(l, "baseConfigurationReferenceRelativePath = ")
      if (index(l, "name = ") == 1) cn[obj] = val(l, "name = ") }
    next }
  l == "isa = XCBuildConfiguration;" { cfg = last }
'

# KEY<US>VALUE lines for an .xcconfig and every file it includes (inline, in order; `#include?` of a
# missing file skipped, `#include` of one reported as `?<US><path>`). $1 the file, $2 the depth.
_lux_xcconfig_vars() {
  local f="$1" line inc us=$'\037'
  [ "$2" -lt 16 ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      '#include'*)
        inc="${line#*\"}"; inc="${inc%%\"*}"
        case "$inc" in /*) ;; *) inc="$(dirname "$f")/$inc" ;; esac
        if [ -f "$inc" ]; then _lux_xcconfig_vars "$inc" $(($2 + 1))
        else case "$line" in '#include?'*) ;; *) printf '?%s%s\n' "$us" "$inc" ;; esac; fi ;;
      *)
        line="$(printf '%s\n' "$line" | sed -E -e 's#//.*$##' -e 's/[[:space:];]*$//')"
        # KEY or KEY[cond=…][…] = VALUE (a condition holds its own `=`)
        printf '%s\n' "$line" | sed -n -E "s/^[[:space:]]*([A-Za-z0-9_]+(\[[^]]*\])*)[[:space:]]*=[[:space:]]*(.*)$/\1$us\3/p" ;;
    esac
  done < "$f"
}

# The MARKETING_VERSION Xcode builds for one configuration of the device archive, or `?<why>`. stdin:
# LAYER<US>KEY<US>VALUE lines, the layers as Xcode stacks them (1 the project's .xcconfig, 2 the
# project's settings, 3 the target's .xcconfig, 4 the target's settings: a higher layer wins, and
# `$(inherited)` is the layer below). Within a layer a value whose conditions all hold for this build
# (`[config=<this configuration>]`, `[sdk=iphoneos*]`-style globs against iphoneos, `[arch=*]` against
# arm64) wins over the plain one. `$(VAR)`, `${VAR}` and `$(VAR:default=v)` expand from the merged
# settings; a VAR nothing sets is unreadable (`?…`) unless it has a default. Bounded: 32 levels, 64
# substitutions, so no input loops (round 4 shipped an unbounded loop that ran a shared box out of
# memory).
_lux_resolve_mv() {
  LC_ALL=C awk -F $'\037' -v cfg="$1" '
    function globre(g,  r, i, ch) { r = "^"; for (i = 1; i <= length(g); i++) { ch = substr(g, i, 1)
        if (ch == "*") r = r ".*"; else if (ch == "?") r = r "."; else if (index(".+^$(){}|\\[]", ch)) r = r "\\" ch; else r = r ch }
      return r "$" }
    function holds(c,  n, parts, i, kv, k, v) { if (c == "") return 1
      gsub(/^\[|\]$/, "", c); n = split(c, parts, /\]\[/)
      for (i = 1; i <= n; i++) { k = parts[i]; v = k; sub(/=.*/, "", k); sub(/^[^=]*=/, "", v)
        if (k == "sdk") { if ("iphoneos" !~ globre(v)) return 0 }
        else if (k == "config") { if (cfg !~ globre(v)) return 0 }
        else if (k == "arch") { if ("arm64" !~ globre(v)) return 0 }
        else return 0 }
      return 1 }
    $2 == "?" { missing = $3; next }
    NF >= 3 { L = $1 + 0; k = $2; base = k; c = ""
      if (match(k, /\[/)) { base = substr(k, 1, RSTART - 1); c = substr(k, RSTART) }
      if (!holds(c)) next
      sp = (c == "") ? 0 : 1
      if (!((L, base) in lv) || sp >= spec[L, base]) { lv[L, base] = $3; spec[L, base] = sp } }
    function at(name, L,   i) { for (i = L; i >= 1; i--) if ((i, name) in lv) { found = i; return lv[i, name] }
      found = 0; return "" }
    function value(name, L, d,   s, i, r) { s = at(name, L); i = found; if (!i) { vfound = 0; return "" }
      r = expand(s, name, i, d); vfound = i; return r }
    function expand(s, name, L, d,   out, k, dflt, v, rest, fi) { out = ""
      if (d > 32) { capped = 1; return "" }
      while (match(s, /\$[({][A-Za-z0-9_]+(:default=[^)}]*)?[)}]/)) { k = substr(s, RSTART + 2, RLENGTH - 3)
        out = out substr(s, 1, RSTART - 1); rest = substr(s, RSTART + RLENGTH)  # before any nested match
        dflt = ""; if (index(k, ":default=")) { dflt = substr(k, index(k, ":default=") + 9); k = substr(k, 1, index(k, ":default=") - 1) }
        if (++subs > 64) { capped = 1; return "" }
        if (k == "inherited") v = value(name, L - 1, d + 1)
        else { v = value(k, 4, d + 1); fi = vfound
          if (!fi) { if (dflt != "") v = dflt; else bad = k } else if (v == "" && dflt != "") v = dflt }
        out = out v; s = rest }
      return out s }
    END { if (missing != "") { print "?the .xcconfig " missing " is not there"; exit }
      r = value("MARKETING_VERSION", 4, 0); gsub(/^[ \t]+|[ \t]+$/, "", r)
      if (capped) print "?MARKETING_VERSION expands through more than 64 substitutions or 32 levels"
      else if (bad != "") print "?MARKETING_VERSION uses $(" bad "), which nothing sets where it is read"; else print r }'
}

# The four layers `_lux_resolve_mv` reads, for one configuration: $1 the project's directory, $2 the
# project configuration's .xcconfig path and $3 its settings, $4 and $5 the target configuration's.
# (A function, not inline in a `$( )`: bash 3.2 misparses a `case` there.)
_lux_layers() {
  local us=$'\037' x p
  for x in "1:$2" "3:$4"; do  # "\002" ends a path; "\001" is one no reader can place
    p="${x#?:}"; p="${p%$'\002'}"
    case "$p" in "") continue ;; *$'\001'*) printf '%s%s?%s%s\n' "${x%%:*}" "$us" "$us" "(a path no reader can place)"; continue ;; esac
    if [ -f "$1/$p" ]; then _lux_xcconfig_vars "$1/$p" 0 | sed "s/^/${x%%:*}$us/"
    else printf '%s%s?%s%s\n' "${x%%:*}" "$us" "$us" "$p"; fi
  done
  printf '%s' "$3" | sed "s/^/2$us/"; printf '%s' "$5" | sed "s/^/4$us/"
}

# The MARKETING_VERSION of each build configuration the app ships (above), one per line, deduplicated:
# what Xcode builds for that configuration's device archive (`_lux_resolve_mv`), through the project's
# and the target's settings and the .xcconfig each is based on (a classic file reference resolved
# through its groups, or an Xcode 16 synchronized folder's `baseConfigurationReferenceAnchor` +
# `baseConfigurationReferenceRelativePath`, the key names XcodeProj reads), with their includes. The
# app's configuration that sets none prints `-`; an extension that sets none, or whose value cannot be
# read here, prints nothing (it inherits, and release.sh reads its built version back from the
# archive). An app value that cannot be read prints `?<why>`. Reads the project, or the file $1.
# Through round 4 the layers were not stacked as Xcode stacks them (a target .xcconfig's stale value
# under a project-level one passed), conditions other than sdk=iphoneos*, `:default=`, a variable the
# project itself sets, and synchronized-folder .xcconfigs were not read. Through app-version v1 an
# extension was not read or bumped at all.
lux_app_marketing_versions() {
  local pbx="${1:-$(lux_pbxproj)}" proj us=$'\037' kind name pset px qset qx v line
  proj="$(dirname "$LUX_APP_DIR/$IOS_PROJECT")"
  LC_ALL=C awk -v id="$IOS_BUNDLE_ID" "$_LUX_SHIPPED_AWK"'
    function emit(tag, set,  n, i, ln) { n = split(set, ln, "\n"); for (i = 1; i <= n; i++) if (ln[i] != "") print tag "\037" ln[i] }
    END { for (c in cfgs) if (cl[c] == projl && projl != "") pc[cn[c]] = c
      for (c in cfgs) { if (!ships(c, cbid[c], cwrap[c])) continue
        q = pc[cn[c]]
        print "C\037" (cbid[c] == id ? "app" : "ext") "\037" cn[c]
        print "PX\037" (q != "" ? xcpath(q) : ""); emit("P", q != "" ? cs[q] : "")
        print "TX\037" xcpath(c); emit("T", cs[c]); print "E" } }
  ' "$pbx" | while IFS= read -r line; do
    case "$line" in
      C"$us"*) kind="${line#C"$us"}"; name="${kind#*"$us"}"; kind="${kind%%"$us"*}"; pset=""; qset=""; px=""; qx="" ;;
      PX"$us"*) qx="${line#PX"$us"}" ;;
      TX"$us"*) px="${line#TX"$us"}" ;;
      P"$us"*) qset="$qset${line#P"$us"}"$'\n' ;;
      T"$us"*) pset="$pset${line#T"$us"}"$'\n' ;;
      E)
        v="$(_lux_layers "$proj" "$qx" "$qset" "$px" "$pset" | _lux_resolve_mv "$name")"
        case "$kind" in app) printf '%s\n' "${v:--}" ;; ext) case "$v" in "" | "?"*) ;; *) printf '%s\n' "$v" ;; esac ;; esac ;;
    esac
  done | sort -u
}

# The project with MARKETING_VERSION (and an sdk-conditional one) set to $1 in the configurations the
# app ships (above) and no others, on stdout. Every other byte is kept, the final newline (or its
# absence) included. A value set in an .xcconfig or a project-level configuration is not rewritten.
lux_render_marketing_version() {
  local pbx nonl=""
  pbx="$(lux_pbxproj)"
  [ -n "$(tail -c 1 "$pbx")" ] && nonl=1
  LC_ALL=C awk -v id="$IOS_BUNDLE_ID" -v new="$1" -v nonl="$nonl" "$_LUX_SHIPPED_AWK"'
    function out(x) { printf "%s%s", sep, x; sep = "\n" }
    function flush(  i, x, k) { for (i = 1; i <= n; i++) { x = buf[i]
        if (shipped(cfg, bid) && x ~ /^[ \t]*"?MARKETING_VERSION(\[[^]]*\])?"? = /) { match(x, /^[ \t]*/); k = x; sub(/^[ \t]*/, "", k); sub(/ = .*/, "", k)
          x = substr(x, 1, RLENGTH) k " = " new ";" }
        out(x) }
      n = 0 }
    /buildSettings = \{/ && !inb { out($0); inb = 1; bid = ""; wrap = ""; n = 0; next }
    inb && /^[ \t]*\};/ { flush(); out($0); inb = 0; next }
    inb { buf[++n] = $0
          if (index(l, "PRODUCT_BUNDLE_IDENTIFIER = ") == 1) bid = val(l, "PRODUCT_BUNDLE_IDENTIFIER = ")
          if (index(l, "WRAPPER_EXTENSION = ") == 1) wrap = val(l, "WRAPPER_EXTENSION = ")
          next }
    { out($0) }
    END { if (inb) flush(); if (NR && nonl == "") printf "\n" }
  ' "$pbx" "$pbx"
}

# The single MARKETING_VERSION of the app target, or a refusal naming what is wrong.
lux_app_marketing_version() {
  local mvs
  [ -f "$(lux_pbxproj)" ] || lux_die "no $(lux_pbxproj): IOS_PROJECT names the app's .xcodeproj"
  mvs="$(lux_app_marketing_versions)"
  [ -n "$mvs" ] || lux_die "no build configuration of an application target with PRODUCT_BUNDLE_IDENTIFIER = $IOS_BUNDLE_ID in $(lux_pbxproj)"
  case "$mvs" in "?"* | *"
?"*)
    case "$mvs" in
      *Pods/*) lux_die "a shipped configuration's MARKETING_VERSION could not be read: $(printf '%s\n' "$mvs" | sed -n 's/^?//p' | head -3 | tr '\n' ' ')(CocoaPods is not installed here: run \`pod install\`, then re-run)" ;;
    esac
    lux_die "a shipped configuration's MARKETING_VERSION could not be read: $(printf '%s\n' "$mvs" | sed -n 's/^?//p' | head -3 | tr '\n' ' ')(set it to a literal version in the project or its .xcconfig)" ;; esac
  [ "$(printf '%s\n' "$mvs" | wc -l | tr -d ' ')" = 1 ] \
    || lux_die "the app's and its extensions' configurations disagree on MARKETING_VERSION: $(printf '%s ' $mvs)(\`make version V=<VERSION>\` resyncs them)"
  [ "$mvs" != "-" ] || lux_die "the app target ($IOS_BUNDLE_ID) sets no MARKETING_VERSION in $(lux_pbxproj)"
  printf '%s\n' "$mvs"
}

# Refuse unless every named fact is declared.
lux_require() {
  local v
  for v in "$@"; do
    eval "[ -n \"\${$v:-}\" ]" || lux_die "$v is not declared: set it in the app's Makefile (FLEET-IOS-STANDARD, app versioning)"
  done
}

LUX_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
lux_require VERSION_SCHEME BUILD_NUMBER

# Layout-aware: an app at the repo root, or nested (apps/ios) with VERSION at the root. Two VERSION files
# would be two sources of truth, so that is a refusal, never a silent pick.
_lux_root="$(git -C "$LUX_APP_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
_lux_root="$( [ -n "$_lux_root" ] && cd "$_lux_root" && pwd -P || true)"
if [ -f "$LUX_APP_DIR/VERSION" ] && [ -n "$_lux_root" ] && [ "$_lux_root" != "$LUX_APP_DIR" ] && [ -f "$_lux_root/VERSION" ]; then
  lux_die "two VERSION files ($LUX_APP_DIR/VERSION and $_lux_root/VERSION): keep the one the repo releases from"
elif [ -f "$LUX_APP_DIR/VERSION" ]; then
  LUX_VERSION_FILE="$LUX_APP_DIR/VERSION"
elif [ -n "$_lux_root" ] && [ -f "$_lux_root/VERSION" ]; then
  LUX_VERSION_FILE="$_lux_root/VERSION"
else
  lux_die "no VERSION file at $LUX_APP_DIR or the repo root"
fi

LUX_VERSION="$(tr -d '[:space:]' < "$LUX_VERSION_FILE")"
case "$VERSION_SCHEME" in
  calver) lux_calver_ok "$LUX_VERSION" \
    || lux_die "VERSION_SCHEME=calver, but VERSION $LUX_VERSION is not YYYY.0M.MICRO (an app live above CalVer declares monotonic)" ;;
  monotonic) lux_version_ok "$LUX_VERSION" \
    || lux_die "VERSION '$LUX_VERSION' ($LUX_VERSION_FILE) is not N.N or N.N.N (integers, no leading zero)" ;;
  *) lux_die "VERSION_SCHEME is '$VERSION_SCHEME': declare calver or monotonic" ;;
esac
LUX_MARKETING_VERSION="$(lux_marketing "$LUX_VERSION")"
lux_version_ok "$LUX_MARKETING_VERSION" \
  || lux_die "VERSION $LUX_VERSION gives the marketing version $LUX_MARKETING_VERSION, which App Store Connect does not read as N.N or N.N.N"

case "$BUILD_NUMBER" in
  commit-count)
    # a shallow clone counts only the commits it fetched: the build number would go backwards
    [ "$(git -C "$LUX_APP_DIR" rev-parse --is-shallow-repository 2>/dev/null)" != true ] \
      || lux_die "BUILD_NUMBER=commit-count in a shallow clone: the count would be wrong (git fetch --unshallow)"
    LUX_BUILD="$(git -C "$LUX_APP_DIR" rev-list --count HEAD 2>/dev/null || true)"
    [ -n "$LUX_BUILD" ] || lux_die "BUILD_NUMBER=commit-count, but $LUX_APP_DIR has no commits to count" ;;
  # UTC: local time goes backwards across a time zone or DST change, and so would the build number
  datestamp) LUX_BUILD="$(date -u +%Y%m%d.%H%M)" ;;
  *) lux_die "BUILD_NUMBER is '$BUILD_NUMBER': declare commit-count or datestamp" ;;
esac
unset _lux_root
export LUX_APP_DIR LUX_VERSION_FILE LUX_VERSION LUX_MARKETING_VERSION LUX_BUILD
