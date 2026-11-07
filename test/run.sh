#!/bin/bash
# Runs each built app alone in a FROM scratch image, and compares its output with its koh.expect.
# usage: run.sh <out dir> [app...]    Runs every app unless some are named.
# Optional env: PLATFORM, and SUFFIX as in build.sh.
#
# An app can also have:
#   koh.args     arguments to run it with
#   koh.service  docker run arguments for something it talks to, reached on 127.0.0.1
#   koh.known    why it's expected to fail. It's still run, and reported if it starts passing.
#   koh.refuses  in place of koh.expect: text it must print as it refuses to start, exiting 70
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
  [ -f "$d/koh.expect" ] && [ -f "$d/koh.gems" ] && run_one "$(basename "$d")" "${d%/}"
done
for d in "$K"/test/apps/*/; do
  [ -f "$d/koh.refuses" ] || continue
  n=$(basename "$d"); wanted "$n" || continue
  if [ ! -f "$OUT/$n" ]; then FAIL=$((FAIL+1)); row "$n" FAIL - - - "not built, see $OUT/$n.build.log"; continue; fi
  docker build --platform "$PLATFORM" -q -f "$K/docker/Dockerfile.out" --build-arg APP="$n" -t "koh-test-$n$S" "$OUT" >/dev/null
  docker run --rm --platform "$PLATFORM" "koh-test-$n$S" > "$TMP/$n.out" 2>&1; rc=$?
  if [ "$rc" = 70 ] && grep -qF "$(cat "$d/koh.refuses")" "$TMP/$n.out"; then PASS=$((PASS+1)); row "$n" ok - - - "refuses as it should"
  else FAIL=$((FAIL+1)); row "$n" FAIL - - - "exit $rc: $(head -1 "$TMP/$n.out" | cut -c1-80)"; fi
done
# One app's database on another's runtime, as a prebuilt runtime would package it. See inner.sh.
run_one cli-prebuilt "$K/examples/cli"
run_one stdlib-prebuilt "$K/examples/stdlib"
run_one json-gem-prebuilt "$K/examples/json-gem" "json 3.1's Ruby files on Ruby's json 2.18 extension"
run_one cext-prebuilt "$K/examples/cext" "the gems' extensions aren't in the runtime"
# Made by the koh binary, with nothing else on the machine. See tool.sh, which also checks what it refuses.
run_one cli-tool "$K/examples/cli"
run_one stdlib-tool "$K/examples/stdlib"
run_one bundled-tool "$K/examples/bundled"
if [ -z "$ONLY" ]; then
  if [ -f "$OUT/database.passed" ]; then PASS=$((PASS+1)); row database ok - - - "the writer against real SQLite"
  else FAIL=$((FAIL+1)); row database FAIL - - - "see $OUT/database.log"; fi
  if [ -f "$OUT/macho.passed" ]; then PASS=$((PASS+1)); row macho ok - - - "the Mach-O rewriter on a made-up binary"
  else FAIL=$((FAIL+1)); row macho FAIL - - - "see $OUT/macho.log"; fi
  if [ -f "$OUT/pe.passed" ]; then PASS=$((PASS+1)); row pe ok - - - "the PE rewriter on a made-up binary"
  else FAIL=$((FAIL+1)); row pe FAIL - - - "see $OUT/pe.log"; fi
  if [ -f "$OUT/app.passed" ]; then PASS=$((PASS+1)); row app ok - - - "reading Gemfile.lock and koh.yml"
  else FAIL=$((FAIL+1)); row app FAIL - - - "see $OUT/app.log"; fi
fi
# What a smaller OpenSSL could break: digests, ciphers, keys and TLS, against itself.
expect_line() {  # <row> <wanted last line> <docker run args...>
  local name=$1 want=$2; shift 2
  if [ "$(docker run --rm --platform "$PLATFORM" "$@" 2>&1 | tail -1)" = "$want" ]; then PASS=$((PASS+1)); row "$name" ok - - - ""
  else FAIL=$((FAIL+1)); row "$name" FAIL - - - "wanted: $want"; fi
}
if wanted tls && [ -f "$OUT/tls" ]; then
  docker build --platform "$PLATFORM" -q -f "$K/docker/Dockerfile.out" --build-arg APP=tls -t "koh-test-tls$S" "$OUT" >/dev/null
  expect_line tls 'tls check passed' --tmpfs /tmp:exec "koh-test-tls$S"
fi
HELLO=$(cat "$K/examples/hello/koh.expect" | tail -1)
HELLO_ARGS=$(cat "$K/examples/hello/koh.args" 2>/dev/null || true)
if [ -f "$OUT/hello" ]; then
  # A shipped binary must not run code from its environment.
  if wanted no-debug-eval; then
    # shellcheck disable=SC2086
    expect_line no-debug-eval "$HELLO" -e KOH_DEBUG_EVAL='puts "evaluated"' "koh-test-hello$S" $HELLO_ARGS
  fi
  # Without /proc, as in a chroot: the binary still has to find itself.
  if wanted no-proc; then
    printf 'FROM alpine:3.22\nCOPY hello /x/hello\nENTRYPOINT ["chroot", "/x", "/hello"]\n' | docker build --platform "$PLATFORM" -q -f - -t "koh-test-noproc$S" "$OUT" >/dev/null
    # shellcheck disable=SC2086
    expect_line no-proc "$HELLO" "koh-test-noproc$S" $HELLO_ARGS
  fi
  # A truncated or damaged file says so, rather than crashing.
  if wanted bad-file; then
    BAD=$TMP/bad; mkdir -p "$BAD"
    perl -e 'open(F,"<:raw",$ARGV[0]); local $/; my $b=<F>; print substr($b,0,length($b)-16), pack("Q<", 0xFFFFFFFFFF), "KOHAKUDB"' "$OUT/hello" > "$BAD/hello"
    chmod +x "$BAD/hello"
    docker build --platform "$PLATFORM" -q -f "$K/docker/Dockerfile.out" --build-arg APP=hello -t "koh-test-bad$S" "$BAD" >/dev/null
    docker run --rm --platform "$PLATFORM" "koh-test-bad$S" > "$TMP/bad.out" 2>&1; rc=$?
    if [ "$rc" = 70 ] && grep -q 'truncated or damaged' "$TMP/bad.out"; then PASS=$((PASS+1)); row bad-file ok - - - ""
    else FAIL=$((FAIL+1)); row bad-file FAIL - - - "exit $rc: $(head -1 "$TMP/bad.out" | cut -c1-80)"; fi
  fi
fi
# Under a sandbox that refuses memfd_create, packed files become unlinked temporary files.
if wanted no-memfd && [ -f "$OUT/vfs" ]; then
  printf '{"defaultAction":"SCMP_ACT_ALLOW","syscalls":[{"names":["memfd_create"],"action":"SCMP_ACT_ERRNO","errnoRet":1}]}' > "$TMP/seccomp.json"
  expect_line no-memfd "$(tail -1 "$K/test/apps/vfs/koh.expect")" --security-opt "seccomp=$TMP/seccomp.json" --tmpfs /tmp:exec "koh-test-vfs$S"
  # With nowhere for them to go, it says what to do about it.
  if docker run --rm --platform "$PLATFORM" --security-opt "seccomp=$TMP/seccomp.json" --read-only "koh-test-vfs$S" 2>&1 | grep -q 'Set TMPDIR'; then PASS=$((PASS+1)); row no-memfd-no-tmp ok - - - ""
  else FAIL=$((FAIL+1)); row no-memfd-no-tmp FAIL - - - "no message about TMPDIR"; fi
fi
echo
echo "$PASS passed, $FAIL failed, $KNOWN known"
[ "$FAIL" = 0 ]
