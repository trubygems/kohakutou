#!/bin/bash
# The examples and test apps built and run on this Mac, with the same koh.* files as build.sh and run.sh.
# usage: native.sh [app...]    Runs every app unless some are named. Run platform/macos/build-ruby.sh or platform/native-layers.sh ensure first.
# Optional env: KOH_WORK and KOH_RUBY_SERIES, see platform/macos/env.sh.
#
# Not covered here, because a Mac can't do them:
#   an empty image        so each binary instead has to link only system libraries, which is checked
#   a koh.service         apps that need one (pg), and any koh.setup that needs Alpine, are skipped
set -u
K=$(cd "$(dirname "$0")/.." && pwd)
. "$K/platform/macos/env.sh"; OUT=$M/out; export KOH_WORK=$M KOH_LIBDIR=$M/static-libs
ONLY="$*"; PASS=0; FAIL=0; KNOWN=0; SKIP=0
STAGE=$(mktemp -d); RUN=$(mktemp -d); LOGS=$M/test-logs; trap 'rm -rf "$STAGE" "$RUN"' EXIT
mkdir -p "$LOGS" "$KOH_LIBDIR" "$M/gems/.installed"
wanted() { [ -z "$ONLY" ] || case " $ONLY " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
row() { printf '%-20s %-7s %8s  %s\n' "$@"; }
pass() { PASS=$((PASS+1)); row "$1" ok "${2:-}" ""; }
fail() { FAIL=$((FAIL+1)); row "$1" FAIL "${3:--}" "$2"; }
# Nothing from this machine's Ruby setup reaches the binary, and a hang is a failure.
run() { ( cd "$RUN" && env -i PATH=/usr/bin:/bin HOME="$RUN" TMPDIR="$RUN" perl -e 'alarm 120; exec @ARGV' "$@" ); }

for d in "$K"/examples/*/ "$K"/test/apps/*/; do
  [ -f "$d/koh.gems" ] && cp -R "$d" "$STAGE/$(basename "$d")"
done
export KOH_APPS=$STAGE
# Installs the gems every build needs, some of which take arguments only platform/macos/build.sh knows.
APPS=' ' sh "$K/platform/macos/build.sh" > "$LOGS/prepare.log" 2>&1 || { tail -20 "$LOGS/prepare.log"; echo "platform/macos/build.sh couldn't prepare, see $LOGS/prepare.log"; exit 1; }
export PATH=$M/ruby/bin:/opt/homebrew/bin:$PATH PKG_CONFIG_LIBDIR=/nonexistent
# For the libraries a koh.setup builds, which have to match the binary's architecture, not this shell's.
export CC="$CLANG -arch $ARCH ${SDKROOT:+-isysroot $SDKROOT}"

prepare() {  # runs an app's koh.setup, then installs its koh.install lines once each
  local line name ver stamp
  # The setup first, as it can install a gem against what it builds, as pg's does with its own libpq.
  [ ! -f koh.setup ] || sh koh.setup || return 1
  if [ -f koh.install ]; then
    while read -r line; do
      case "$line" in ''|\#*) continue ;; esac
      # shellcheck disable=SC2086
      set -- ${line#--force }; name=$1; ver=$3
      [ -d "$M/gems/gems/$name-$ver" ] && continue
      stamp=$M/gems/.installed/$(printf '%s' "$line" | cksum | cut -d' ' -f1)
      [ -f "$stamp" ] && continue
      # shellcheck disable=SC2086
      gem install --no-document --install-dir "$M/gems" --platform ruby $line || return 1
      : > "$stamp"
    done < koh.install
  fi
}

# Everything it links has to be on every Mac.
foreign_libs() { otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)'; }

printf '%-20s %-7s %8s  %s\n' app result size ""
for d in "$STAGE"/*/; do
  name=$(basename "$d"); d=${d%/}; log=$LOGS/$name.log
  if [ "$name" = pg ]; then
    # env.sh leaves only the system dirs on PATH, and Intel's Homebrew is in /usr/local. Homebrew runs without
    # the cross-build's variables, in case it builds from source.
    brew_bin=$(command -v brew || ls /opt/homebrew/bin/brew /usr/local/bin/brew 2>/dev/null | head -1 || true)
    brew() { env -u CC -u AR -u RANLIB -u ARCH -u SDKROOT -u MACOSX_DEPLOYMENT_TARGET -u PKG_CONFIG_LIBDIR \
      PATH="$(dirname "$brew_bin"):/usr/bin:/bin:/usr/sbin:/sbin" "$brew_bin" "$@"; }
    if [ -z "$(command -v pg_ctl || true)" ] && [ -n "$brew_bin" ]; then
      formula="$(brew list --formula 2>/dev/null | grep '^postgresql@' | sort -V | tail -1 || true)"
      if [ -z "$formula" ]; then
        brew install postgresql@17 > "$LOGS/pg-brew.log" 2>&1 || { tail -20 "$LOGS/pg-brew.log"; true; }
        formula="$(brew list --formula 2>/dev/null | grep '^postgresql@' | sort -V | tail -1 || true)"
      fi
      if [ -n "$formula" ]; then
        prefix="$(brew --prefix "$formula" 2>/dev/null || true)"
        if [ -n "$prefix" ] && [ -x "$prefix/bin/pg_ctl" ]; then export PATH="$prefix/bin:$PATH"; fi
      fi
    fi
    if command -v pg_ctl >/dev/null 2>&1; then
      PGDATA="${KOH_WORK:-${M}}/test-pgdata"
      if [ ! -f "$PGDATA/PG_VERSION" ]; then
        rm -rf "$PGDATA"
        mkdir -p "$PGDATA"
        initdb -D "$PGDATA" >/dev/null 2>&1 || true
      fi
      if ! pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1; then
        pg_ctl -D "$PGDATA" -l "$PGDATA/postgres.log" -o "-p 5432 -i" start >/dev/null 2>&1 || true
        for _ in $(seq 1 30); do pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1 && break; sleep 1; done
        pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1 || tail -20 "$PGDATA/postgres.log" 2>/dev/null || true
      fi
      psql -d postgres -c "CREATE USER postgres WITH PASSWORD 'example' SUPERUSER LOGIN;" >/dev/null 2>&1 || true
      psql -d postgres -c "ALTER USER postgres WITH SUPERUSER PASSWORD 'example';" >/dev/null 2>&1 || true
    fi
  fi
  wanted "$name" || continue
  if [ "$name" != pg ] && { [ -f "$d/koh.service" ] || { [ -f "$d/koh.libs" ] && [ ! -f "$d/koh.libs.macos" ]; }; }; then SKIP=$((SKIP+1)); row "$name" skip - "needs a service or libraries from Docker"; continue; fi
  if ! ( cd "$d" && prepare ) > "$log" 2>&1 || ! APPS=$name sh "$K/platform/macos/build.sh" >> "$log" 2>&1; then
    if [ -f "$d/koh.known" ]; then KNOWN=$((KNOWN+1)); row "$name" known - "not built: $(cat "$d/koh.known")"
    else fail "$name" "not built, see $log"; tail -40 "$log"; fi
    continue
  fi
  bin=$OUT/$name; mib=$(awk -v b="$(wc -c < "$bin")" 'BEGIN{printf "%.1fM", b/1048576}')
  if libs=$(foreign_libs "$bin"); then fail "$name" "links $(echo "$libs" | tr '\n' ' ')" "$mib"; continue; fi
  args=(); [ -f "$d/koh.args" ] && read -r -a args < "$d/koh.args"
  run "$bin" ${args[@]+"${args[@]}"} > "$RUN/out" 2> "$RUN/err"; rc=$?
  if [ -f "$d/koh.refuses" ]; then
    if [ "$rc" = 70 ] && grep -qF "$(cat "$d/koh.refuses")" "$RUN/err"; then pass "$name" "$mib"; else fail "$name" "exit $rc: $(head -1 "$RUN/err" | cut -c1-80)" "$mib"; fi
    continue
  fi
  if [ -f "$d/koh.expect" ]; then
    [ "$rc" = 0 ] && diff -q "$d/koh.expect" "$RUN/out" >/dev/null; ok=$?
  else
    # An app with no koh.expect prints its own verdict last.
    [ "$rc" = 0 ] && tail -1 "$RUN/out" | grep -q ' passed$'; ok=$?
  fi
  if [ "$ok" = 0 ]; then
    if [ -f "$d/koh.known" ]; then fail "$name" "passes now, so remove koh.known" "$mib"; else pass "$name" "$mib"; fi
  elif [ -f "$d/koh.known" ]; then KNOWN=$((KNOWN+1)); row "$name" known "$mib" "$(cat "$d/koh.known")"
  else
    fail "$name" "exit $rc" "$mib"
    [ -f "$d/koh.expect" ] && diff "$d/koh.expect" "$RUN/out" | head -12 | cut -c1-150
    head -8 "$RUN/err" | cut -c1-200
  fi
done

# A shipped binary must not run code from its environment.
if wanted no-debug-eval && [ -x "$OUT/hello" ]; then
  read -r -a args < "$K/examples/hello/koh.args"
  if [ "$(run env KOH_DEBUG_EVAL='puts "evaluated"' "$OUT/hello" "${args[@]}" 2>&1 | tail -1)" = "$(tail -1 "$K/examples/hello/koh.expect")" ]; then pass no-debug-eval
  else fail no-debug-eval "wanted hello's usual output"; fi
fi

if wanted macho; then
  if ruby "$K/test/archive_test.rb" > "$LOGS/archive.log" 2>&1; then pass archive; else fail archive "see $LOGS/archive.log"; fi
  if ruby "$K/test/macho_test.rb" > "$LOGS/macho.log" 2>&1; then pass macho; else fail macho "see $LOGS/macho.log"; fi
  if ruby "$K/test/pe_test.rb" > "$LOGS/pe.log" 2>&1; then pass pe; else fail pe "see $LOGS/pe.log"; fi
  if ruby "$K/test/prune_test.rb" > "$LOGS/prune.log" 2>&1; then pass prune; else fail prune "see $LOGS/prune.log"; fi
  if ruby "$K/test/app_test.rb" > "$LOGS/app.log" 2>&1; then pass app; else fail app "see $LOGS/app.log"; fi
  if ruby "$K/test/exts_test.rb" > "$LOGS/exts.log" 2>&1; then pass exts; else fail exts "see $LOGS/exts.log"; fi
fi

# What koh made has to be valid to Apple's tools, though it used none of them, and to run.
check_tool_binary() {  # <binary> <app>
  local name=$2-tool app=$K/examples/$2 args=() mib
  mib=$(awk -v b="$(wc -c < "$1")" 'BEGIN{printf "%.1fM", b/1048576}')
  if ! codesign -v --strict "$1" > "$LOGS/$name.log" 2>&1; then fail "$name" "bad signature, see $LOGS/$name.log" "$mib"; return; fi
  if libs=$(foreign_libs "$1"); then fail "$name" "links $(echo "$libs" | tr '\n' ' ')" "$mib"; return; fi
  [ -f "$app/koh.args" ] && read -r -a args < "$app/koh.args"
  if run "$1" ${args[@]+"${args[@]}"} > "$RUN/out" 2>> "$LOGS/$name.log" && diff -q "$app/koh.expect" "$RUN/out" >/dev/null; then pass "$name" "$mib"
  else fail "$name" "wrong output, see $LOGS/$name.log" "$mib"; fi
}

# The prebuilt runtime, and koh packaging apps onto it with no Ruby, compiler or Apple's tools on the PATH. CI has
# fetched or built the runtime layer, which this keeps to, as it's what gets released.
if wanted koh; then
  if [ "$(cat "$M/.layer-runtime" 2>/dev/null)" = "$(bash "$K/platform/native-layers.sh" key runtime)" ] ||
     sh "$K/platform/macos/build-runtime.sh" > "$LOGS/runtime.log" 2>&1; then
    # A runtime with no app says so, rather than crashing.
    run "$OUT/runtime" > "$RUN/out" 2> "$RUN/err"; rc=$?
    if [ "$rc" = 70 ] && grep -q 'unreadable' "$RUN/err"; then pass runtime; else fail runtime "exit $rc: $(head -1 "$RUN/err" | cut -c1-80)"; fi
    T=$RUN/tool; mkdir -p "$T/bin" "$T/apps"
    cp "$OUT/koh" "$T/bin/koh"
    for app in cli stdlib bundled sinatra ffi; do cp -R "$K/examples/$app" "$T/apps/$app"; done
    if ( cd "$T" && perl -e 'alarm 300; exec @ARGV' env -i PATH="$T/bin:/bin" HOME="$T" TMPDIR="$T" KOH_TOOL_APPS="$T/apps" sh "$K/test/tool-inner.sh" ) > "$LOGS/koh.log" 2>&1; then
      pass koh
      check_tool_binary "$T/out/cli-tool" cli
      check_tool_binary "$T/out/stdlib-tool" stdlib
      check_tool_binary "$T/out/bundled-tool" bundled
    else
      fail koh "see $LOGS/koh.log"; tail -5 "$LOGS/koh.log" | cut -c1-200
    fi
  else
    fail runtime "not built, see $LOGS/runtime.log"
  fi
fi

echo
echo "$PASS passed, $FAIL failed, $KNOWN known, $SKIP skipped"
[ "$FAIL" = 0 ]
