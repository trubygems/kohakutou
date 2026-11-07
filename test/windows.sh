#!/bin/bash
# Runs test apps natively on Windows, through platform/windows/build.sh.
# Usage: bash test/windows.sh [app...]
set -u
K=$(cd "$(dirname "$0")/.." && pwd)
: "${KOH_WORK:=$HOME/koh}"
M=$(cygpath -u "$KOH_WORK")
OUT=$(cygpath -u "$M/out")
export KOH_WORK="$KOH_WORK" KOH_LIBDIR="$M/static-libs" PATH="$M/ruby/bin:/clangarm64/bin:/usr/bin:${PATH:-}"
ONLY="$*"; PASS=0; FAIL=0; SKIP=0; STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$OUT"

wanted() { [ -z "$ONLY" ] || case " $ONLY " in *" $1 "*) return 0 ;; esac; }

row() { printf '%-20s %-7s %s\n' "$@"; }
for d in "$K"/examples/*/ "$K"/test/apps/*/; do
  [ -f "$d/koh.gems" ] && cp -R "$d" "$STAGE/$(basename "$d")"
done
export KOH_APPS="$STAGE"

for d in "$STAGE"/*/; do
  name=$(basename "$d"); d=${d%/}; log="$OUT/$name.build.log"
  wanted "$name" || continue
  if [ -f "$K/test/apps/$name/koh.service" ] || [ -f "$K/test/apps/$name/koh.libs" ]; then
    SKIP=$((SKIP+1)); row "$name" skip "needs a service or library not linked on Windows"; continue
  fi
  # App gems are installed by build/install-gems.sh; koh.install is Linux-oriented and not reproducible here.
  if [ -f "$d/koh.setup" ]; then
    if ! (cd "$d" && CC=clang AR=llvm-ar KOH_LIBDIR="$KOH_LIBDIR" bash koh.setup) >>"$log" 2>&1; then
      FAIL=$((FAIL+1)); row "$name" FAIL "setup failed, see $log"; tail -10 "$log"; continue
    fi
  fi
  if ! APPS="$name" bash "$K/platform/windows/build.sh" >>"$log" 2>&1; then
    FAIL=$((FAIL+1)); row "$name" FAIL "not built, see $log"
    echo "=== diagnostics ==="; grep -nEi 'error|failed|undefined|cannot|No such' "$log" | grep -v 'LNK4217' | tail -30
    echo "=== tail ==="; tail -30 "$log"
    continue
  fi
  bin="$OUT/$name.exe"
  args=()
  [ -f "$K/test/apps/$name/koh.args" ] && read -r -a args < "$K/test/apps/$name/koh.args"
  if [ -f "$K/test/apps/$name/koh.refuses" ]; then
    out="$OUT/$name.run.log"; "$bin" "${args[@]}" >"$out" 2>&1; rc=$?
    if [ "$rc" = 70 ] && grep -qF "$(cat "$K/test/apps/$name/koh.refuses")" "$out"; then
      PASS=$((PASS+1)); row "$name" ok
    else
      FAIL=$((FAIL+1)); row "$name" FAIL "exit $rc: $(head -1 "$out")"; head -5 "$out"
    fi
  else
    out="$OUT/$name.run.log"; "$bin" "${args[@]}" >"$out" 2>&1; rc=$?
    expect=$(cat "$K/test/apps/$name/koh.expect" 2>/dev/null || true)
    if [ -n "$expect" ]; then
      if [ "$rc" = 0 ] && diff -q "$K/test/apps/$name/koh.expect" "$out" >/dev/null; then
        PASS=$((PASS+1)); row "$name" ok
      else
        FAIL=$((FAIL+1)); row "$name" FAIL "exit $rc"
        diff "$K/test/apps/$name/koh.expect" "$out" | head -8
      fi
    else
      if [ "$rc" = 0 ] && tail -1 "$out" | grep -q ' passed$'; then
        PASS=$((PASS+1)); row "$name" ok
      else
        FAIL=$((FAIL+1)); row "$name" FAIL "exit $rc"
        head -8 "$out"
      fi
    fi
  fi
done

echo "$PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" = 0 ]
