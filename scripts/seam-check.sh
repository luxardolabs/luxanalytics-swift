#!/usr/bin/env bash
# luxios:app-seam-check asset v1 - DO NOT edit this marker line; stage 0 holds this file byte for byte to the pinned luxios. Re-install with `bash $LUXIOS/scripts/install.sh`.
#
# Prove an archived app carries no UI-test launch seam (luxios's assets/uitests/UITestLaunch.swift), from
# what the toolchain did, never from the project's source:
#
#   1. the archive's build log holds the compiler command lines (swiftc, swift-frontend, clang): a log
#      without one proves nothing, so it is red;
#   2. no compiler command line, nor any response file one names (`@<path>`), defines DEBUG (`-D DEBUG`,
#      `-DDEBUG`, `-DDEBUG=…`, quoted or not): DEBUG is what compiles the seam, and the app code that
#      reads it, in. A response file that cannot be read is red;
#   3. no file of the archived app at any depth (the executable, every embedded framework, extension
#      and resource), read as bytes, carries the seam's launch argument.
#
#   seam-check.sh <the .xcarchive> <the archive's xcodebuild log>
#
# release.sh runs it on a clean archive, before the export and upload. Exit 1 on a finding or on anything
# it cannot read: it fails closed.
set -uo pipefail
export LC_ALL=C
SEAM_ARG='-LuxiosUITestLaunch.v1'
ARCHIVE="${1:-}"
LOG="${2:-}"
[ -n "$ARCHIVE" ] && [ -n "$LOG" ] || { echo "usage: seam-check.sh <the .xcarchive> <the archive's xcodebuild log>" >&2; exit 2; }
red() { echo "🔴 seam-check: $*: nothing was uploaded"; exit 1; }
[ -d "$ARCHIVE/Products" ] || red "$ARCHIVE holds no Products: it is not an archive"
[ -f "$LOG" ] && [ -r "$LOG" ] || red "the archive log $LOG cannot be read"

# The compiler commands and every response file they name, read as words the way the shell and the
# compiler read them (a path with a space is escaped `\ ` or quoted; a response file holds one argument
# per line, possibly quoted). DEBUG is defined by `-D DEBUG`, `-DDEBUG` or `-DDEBUG=<value>`, alone or
# behind `-Xcc`. A word `@<path>` is a response file, except a dyld runpath (`@executable_path/…`,
# `@loader_path/…`, `@rpath/…`), which every link line carries. Prints `ok <commands> <response files>`,
# `debug <why>` when DEBUG is defined, or `red <why>`.
verdict="$(python3 -I - "$LOG" <<'PY'
import re, shlex, sys

COMPILER = re.compile(r'(^|[\s/"])(swiftc|swift-frontend|clang|clang\+\+)([\s"]|$)')
DEBUG = re.compile(r"DEBUG(=.*)?", re.S)
RUNPATH = ("@executable_path", "@loader_path", "@rpath")
JOINED = re.compile(r"-D\s*DEBUG(=.*)?", re.S)


def defines_debug(words):
    for i, w in enumerate(words):
        if JOINED.fullmatch(w):
            return True
        if w == "-D" and i + 1 < len(words) and DEBUG.fullmatch(words[i + 1]):
            return True
    return False


def red(why, kind="red"):
    print(kind + " " + why)
    sys.exit(0)


def response_files(words):
    return [w[1:] for w in words if w.startswith("@") and len(w) > 1 and not w.startswith(RUNPATH)]


try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as fh:
        lines = [ln.rstrip("\n") for ln in fh if COMPILER.search(ln)]
except OSError as e:
    red(f"the archive log cannot be read ({e})")
if not lines:
    red(
        "the archive log holds no compiler command line (swiftc, swift-frontend or clang), so what the "
        "archive compiled is unknown: archive with xcodebuild's full output (not -quiet) and a clean build"
    )
seen, todo = set(), []
for ln in lines:
    try:
        words = shlex.split(ln)
    except ValueError:
        red(f"a compiler command line cannot be split into its words (an unbalanced quote): {ln.strip()[:200]}")
    if defines_debug(words):
        red(f"the archive compiled with DEBUG defined, which compiles the UI-test seam in: {ln.strip()[:300]}", "debug")
    todo += response_files(words)
while todo:
    f = todo.pop()
    if f in seen:
        continue
    seen.add(f)
    try:
        with open(f, encoding="utf-8", errors="replace") as fh:
            words = shlex.split(fh.read())
    except (OSError, ValueError) as e:
        red(f"the response file {f}, named on a compiler command line, cannot be read, so its flags are unknown ({e})")
    if defines_debug(words):
        red(f"the response file {f} defines DEBUG, which compiles the UI-test seam in", "debug")
    todo += [r for r in response_files(words) if r not in seen]
print(f"ok {len(lines)} {len(seen)}")
PY
)" || red "python3 could not read the archive log"
case "$verdict" in
  "ok "*) set -- $verdict; n_cmd="$2"; n_rsp="$3" ;;
  "red "*) red "${verdict#red }" ;;
  "debug "*) red "${verdict#debug }
   A Release configuration must not define DEBUG (SWIFT_ACTIVE_COMPILATION_CONDITIONS, OTHER_SWIFT_FLAGS, OTHER_CFLAGS, a package's unsafeFlags)" ;;
  *) red "the compiler commands were not read" ;;
esac

n=$(find -L "$ARCHIVE/Products" -type f | wc -l | tr -d ' ')
[ "$n" -gt 0 ] || red "$ARCHIVE/Products holds no file"
rc=0
found="$(grep -R -l -a -F -e "$SEAM_ARG" -- "$ARCHIVE/Products" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  red "the UI-test seam's launch argument is in the archived app:
$(printf '%s\n' "$found" | sed "s|^$ARCHIVE/||; s/^/    /")"
elif [ "$rc" -ne 1 ]; then
  red "grep could not read $ARCHIVE/Products (exit $rc)"
fi
echo "   ✅ seam-check: $n_cmd compiler command(s) and $n_rsp response file(s) define no DEBUG; no seam argument in $n file(s) of the archive"
