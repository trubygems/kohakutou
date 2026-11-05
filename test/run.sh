#!/bin/bash
# Runs each built app alone in a FROM scratch image, and compares its output with its koh.expect.
# usage: run.sh <out dir> [app...]    Runs every app unless some are named.
# Optional env: PLATFORM, and SUFFIX as in build.sh.
#
# An app can also have:
#   koh.args     arguments to run it with
#   koh.service  docker run arguments for something it talks to, reached on 127.0.0.1
#   koh.known    why it's expected to fail. It's still run, and reported if it starts passing.
set -u
OUT=$(cd "${1:?usage: run.sh <out dir> [app...]}" && pwd); shift
K=$(cd "$(dirname "$0")/.." && pwd); PLATFORM=${PLATFORM:-linux/arm64}; S=${SUFFIX:-}
PASS=0; FAIL=0; KNOWN=0; TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
wanted() { [ -z "$ONLY" ] || case " $ONLY " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
ONLY="$*"

row() { printf '%-20s %-7s %6s MiB %6s MiB %6s ms  %s\n' "$@"; }
row app result "disk" "gzip" "time" ""

# run_one <name> <dir with the koh files> [want_failure_reason]
run_one() {
  local n=$1 d=$2 why=${3:-} bin=$OUT/$1 args=() net=() svc=""
  wanted "$n" || return 0
  if [ ! -f "$bin" ]; then
    if [ -n "$why" ] || [ -f "$d/koh.known" ]; then KNOWN=$((KNOWN+1)); row "$n" known - - - "not built: $(cat "$d/koh.known" 2>/dev/null || echo "$why")"
    else FAIL=$((FAIL+1)); row "$n" FAIL - - - "not built, see $OUT/$n.build.log"; fi
    return 0
  fi
  docker build --platform "$PLATFORM" -q -f "$K/docker/Dockerfile.out" --build-arg APP="$n" -t "koh-test-$n$S" "$OUT" >/dev/null || { FAIL=$((FAIL+1)); row "$n" FAIL - - - "image failed"; return 0; }
  [ -f "$d/koh.args" ] && read -r -a args < "$d/koh.args"
  if [ -f "$d/koh.service" ]; then
    svc=koh-test-svc-$n$S; docker rm -f "$svc" >/dev/null 2>&1
    # shellcheck disable=SC2046
    docker run -d --name "$svc" $(cat "$d/koh.service") >/dev/null; net=(--network "container:$svc")
  fi
  local s e got=$TMP/$n.out err=$TMP/$n.err rc mib gz ms
  s=$(perl -MTime::HiRes=time -e 'printf "%d", time()*1000')
  docker run --rm --platform "$PLATFORM" --tmpfs /tmp:exec ${net[@]+"${net[@]}"} "koh-test-$n$S" ${args[@]+"${args[@]}"} > "$got" 2> "$err"; rc=$?
  e=$(perl -MTime::HiRes=time -e 'printf "%d", time()*1000')
  [ -z "$svc" ] || docker rm -f "$svc" >/dev/null 2>&1
  ms=$((e-s)); mib=$(awk -v b="$(wc -c < "$bin")" 'BEGIN{printf "%.1f", b/1048576}')
  gz=$(gzip -9c "$bin" | wc -c | awk '{printf "%.1f", $1/1048576}')
  local ok=0; [ "$rc" = 0 ] && diff -q "$d/koh.expect" "$got" >/dev/null && ok=1
  if [ -n "$why" ]; then
    # This one must fail. Passing would mean a mismatch had gone unnoticed.
    if [ "$ok" = 0 ]; then PASS=$((PASS+1)); row "$n" ok "$mib" "$gz" "$ms" "fails as it should: $(grep -m1 -E 'Error|error' "$err" | cut -c1-70)"
    else FAIL=$((FAIL+1)); row "$n" FAIL "$mib" "$gz" "$ms" "should have failed: $why"; fi
    return 0
  fi
  if [ "$ok" = 1 ]; then
    if [ -f "$d/koh.known" ]; then FAIL=$((FAIL+1)); row "$n" FIXED "$mib" "$gz" "$ms" "passes now, so remove koh.known"
    else PASS=$((PASS+1)); row "$n" ok "$mib" "$gz" "$ms" ""; fi
  elif [ -f "$d/koh.known" ]; then KNOWN=$((KNOWN+1)); row "$n" known "$mib" "$gz" "$ms" "$(cat "$d/koh.known")"
  else
    FAIL=$((FAIL+1)); row "$n" FAIL "$mib" "$gz" "$ms" "exit $rc"
    diff "$d/koh.expect" "$got" | head -12 | cut -c1-150; head -8 "$err" | cut -c1-200
  fi
}

for d in "$K"/examples/*/ "$K"/test/apps/*/; do
  [ -f "$d/koh.expect" ] && run_one "$(basename "$d")" "${d%/}"
done
# One app's database on another's runtime, as a prebuilt runtime would package it. See inner.sh.
run_one cli-prebuilt "$K/examples/cli"
run_one stdlib-prebuilt "$K/examples/stdlib"
run_one json-gem-prebuilt "$K/examples/json-gem" "json 3.1's Ruby files on Ruby's json 2.18 extension"
run_one cext-prebuilt "$K/examples/cext" "the gems' extensions aren't in the runtime"
# What a smaller OpenSSL could break: digests, ciphers, keys and TLS, against itself.
if wanted tls && [ -f "$OUT/stdlib" ]; then
  if docker run --rm --platform "$PLATFORM" --tmpfs /tmp:exec -e CRATE_DEBUG_EVAL="$(cat "$K/experiments/tls.rb")" "koh-test-stdlib$S" 2>&1 | tail -1 | grep -q 'tls check passed'; then
    PASS=$((PASS+1)); row tls ok - - - ""
  else FAIL=$((FAIL+1)); row tls FAIL - - - "see experiments/tls.rb"; fi
fi
echo
echo "$PASS passed, $FAIL failed, $KNOWN known"
[ "$FAIL" = 0 ]
