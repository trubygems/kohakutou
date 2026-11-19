#!/bin/bash
# Runs test apps natively on Windows, through platform/windows/build.sh.
# Usage: bash test/windows.sh [app...]
set -u
K=$(cd "$(dirname "$0")/.." && pwd)
: "${KOH_WORK:=$HOME/koh}"
M=$(cygpath -u "$KOH_WORK")
. "$K/platform/windows/env.sh"
OUT=$(cygpath -u "$M/out")
export KOH_WORK="$KOH_WORK" KOH_LIBDIR="$M/static-libs" TMPDIR="$OUT" PATH="$M/ruby/bin:$KOH_PATH:/usr/bin:${PATH:-}"
# A runner can have its own Ruby's GEM_PATH set, and the vfs test checks the binary doesn't pass one on.
unset GEM_PATH GEM_HOME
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
  if [ "$name" = pg ]; then
    if [ -n "$(command -v pg_ctl 2>/dev/null || true)" ]; then
      # GitHub's image sets these for its own Postgres; this cluster's superuser is whoever ran initdb.
      unset PGUSER PGPASSWORD PGDATABASE PGHOST PGPORT PGDATA
      PGDATA="${KOH_WORK}/test-pgdata"
      PGDATAU="$(cygpath -u "$PGDATA")"
      if [ ! -f "$PGDATAU/PG_VERSION" ]; then
        rm -rf "$PGDATAU"
        mkdir -p "$PGDATAU"
        initdb -D "$PGDATAU" >/dev/null 2>&1 || true
      fi
      if ! pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1; then
        pg_ctl -D "$PGDATAU" -l "$PGDATAU/postgres.log" -o "-p 5432 -i" start >/dev/null 2>&1 || true
        for _ in $(seq 1 30); do pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1 && break; sleep 1; done
      fi
      # The test only sees a refused connection, so say here why the server isn't up.
      pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1 || { echo "postgres isn't ready:"; tail -20 "$PGDATAU/postgres.log" 2>&1; }
      psql -d postgres -c "CREATE USER postgres WITH PASSWORD 'example' SUPERUSER LOGIN;" >/dev/null 2>&1 || true
      psql -d postgres -c "ALTER USER postgres WITH SUPERUSER PASSWORD 'example';" >/dev/null || echo "couldn't set the postgres user's password"
    else
      echo "no pg_ctl on PATH, so no postgres for the pg test"
    fi
  fi
  wanted "$name" || continue
  if [ "$name" != pg ] && { [ -f "$d/koh.service" ] || { [ -f "$d/koh.libs" ] && [ ! -f "$d/koh.libs.windows" ]; }; }; then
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
  if [ ! -f "$bin" ]; then
    FAIL=$((FAIL+1)); row "$name" FAIL "missing binary $bin (build produced no output)"
    echo "=== build log ==="; tail -30 "$log"
    continue
  fi
  args=()
  [ -f "$d/koh.args" ] && read -r -a args < "$d/koh.args"
  if [ -f "$d/koh.refuses" ]; then
    out="$OUT/$name.run.log"; "$bin" "${args[@]}" >"$out" 2>&1; rc=$?
    if [ "$rc" = 70 ] && grep -qF "$(cat "$d/koh.refuses")" "$out"; then
      PASS=$((PASS+1)); row "$name" ok
    else
      FAIL=$((FAIL+1)); row "$name" FAIL "exit $rc: $(head -1 "$out")"; head -5 "$out"
    fi
  else
    out="$OUT/$name.run.log"; "$bin" "${args[@]}" >"$out" 2>&1; rc=$?
    expect=$(cat "$d/koh.expect" 2>/dev/null || true)
    if [ -n "$expect" ]; then
      if [ "$rc" = 0 ] && diff -q --strip-trailing-cr "$d/koh.expect" "$out" >/dev/null; then
        PASS=$((PASS+1)); row "$name" ok
      else
        FAIL=$((FAIL+1)); row "$name" FAIL "exit $rc"
        diff --strip-trailing-cr "$d/koh.expect" "$out" | head -8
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

# KOH_EXTRACT: the vfs app again, each read through a temp file as before memory reads, with both times.
if wanted vfs && [ -f "$OUT/vfs.exe" ]; then
  ok=1; times=""
  for run in memory extract; do
    s=$(date +%s%N); KOH_EXTRACT=$([ $run = extract ] && echo 1) "$OUT/vfs.exe" >"$OUT/vfs-$run.log" 2>&1 || ok=0
    times="$times $run $((($(date +%s%N) - s) / 1000000)) ms"
    diff -q --strip-trailing-cr "$K/test/apps/vfs/koh.expect" "$OUT/vfs-$run.log" >/dev/null || ok=0
  done
  if [ "$ok" = 1 ]; then PASS=$((PASS+1)); row vfs-extract ok "$times"
  else FAIL=$((FAIL+1)); row vfs-extract FAIL "$times"; tail -n 5 "$OUT"/vfs-memory.log "$OUT"/vfs-extract.log; fi
fi

# KOH_CACHE: the vfs app again, extracting into a cache and then reading from it, with the times of each. Only
# what's extracted goes there, so this extracts every read.
if wanted vfs && [ -f "$OUT/vfs.exe" ]; then
  c="$OUT/koh-cache"; rm -rf "$c"; ok=1; times=""
  for run in fill hit; do
    s=$(date +%s%N); KOH_EXTRACT=1 KOH_CACHE="$(cygpath -w "$c")" "$OUT/vfs.exe" >"$OUT/vfs-cache-$run.log" 2>&1 || ok=0
    times="$times $run $((($(date +%s%N) - s) / 1000000)) ms"
    diff -q --strip-trailing-cr "$K/test/apps/vfs/koh.expect" "$OUT/vfs-cache-$run.log" >/dev/null || ok=0
  done
  # One directory for the db, holding the app as packed.
  [ "$(find "$c" -mindepth 1 -maxdepth 1 -name 'koh-*' | wc -l)" = 1 ] && [ -f "$(find "$c" -path '*/app/main.rb' | head -1)" ] || ok=0
  if [ "$ok" = 1 ]; then PASS=$((PASS+1)); row vfs-cache ok "$times"
  else FAIL=$((FAIL+1)); row vfs-cache FAIL "$times"; tail -n 5 "$OUT"/vfs-cache-*.log; find "$c" -maxdepth 3 | head; fi
fi

echo "$PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" = 0 ]
