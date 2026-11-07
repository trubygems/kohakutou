#!/bin/bash
# The examples and test apps built and run on this Mac, with the same koh.* files as build.sh and run.sh.
# usage: native.sh [app...]    Runs every app unless some are named. Run platform/macos/build-ruby.sh or platform/native-layers.sh ensure first.
# Optional env: KOH_WORK and KOH_RUBY_SERIES, see platform/macos/env.sh.
#
# Not covered here, because a Mac can't do them or because the Mach-O section rules them out:
#   an empty image        so each binary instead has to link only system libraries, which is checked
#   a koh.service         apps that need one (pg), and any koh.setup that needs Alpine, are skipped
#   a prebuilt runtime    the database is linked in, so there's no joining one to a runtime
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
export PATH=$M/ruby/bin:$PATH PKG_CONFIG_LIBDIR=/nonexistent

prepare() {  # installs an app's koh.install lines once each, and runs its koh.setup
  local line name ver stamp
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
  [ ! -f koh.setup ] || sh koh.setup
}

# Everything it links has to be on every Mac.
foreign_libs() { otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)'; }

printf '%-20s %-7s %8s  %s\n' app result size ""
for d in "$STAGE"/*/; do
  name=$(basename "$d"); d=${d%/}; log=$LOGS/$name.log
  wanted "$name" || continue
  if [ -f "$d/koh.service" ] || [ -f "$d/koh.libs" ]; then SKIP=$((SKIP+1)); row "$name" skip - "needs a service or libraries from Docker"; continue; fi
  if ! ( cd "$d" && prepare ) > "$log" 2>&1 || ! APPS=$name sh "$K/platform/macos/build.sh" >> "$log" 2>&1; then
    if [ -f "$d/koh.known" ]; then KNOWN=$((KNOWN+1)); row "$name" known - "not built: $(cat "$d/koh.known")"
    else fail "$name" "not built, see $log"; fi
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

echo
echo "$PASS passed, $FAIL failed, $KNOWN known, $SKIP skipped"
[ "$FAIL" = 0 ]
