#!/bin/bash
if [ -n "${KOH_ARCH:-}" ] && [ "${KOH_ARCH}" != "$(uname -m)" ] && command -v arch >/dev/null 2>&1; then exec arch -"${KOH_ARCH}" "$0" "$@"; fi
# Native round trip of the Mac binaries, in the shape of ../../examples/pact_broker/roundtrip.sh
OUT=${1:?usage: roundtrip.sh <dir holding the broker and client binaries>}; HERE=$(cd "$(dirname "$0")/../../examples/pact_broker" && pwd); PACT=$HERE/GettingStartedOrderWeb-GettingStartedOrderApi.json
C=GettingStartedOrderWeb; P=GettingStartedOrderApi; PORT=${PORT:-19393}; H=http://127.0.0.1:$PORT; U=/pacts/provider/$P/consumer/$C/latest
T=$(mktemp -d); FAILED=0; now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time()*1000'; }
ok() { if "${@:2}" >$T/o 2>&1; then echo "ok    $1"; else echo "FAIL  $1"; FAILED=$((FAILED+1)); cut -c1-300 $T/o | tail -12; fi; }
start() { (cd $T; PORT=$PORT PACT_BROKER_DATABASE_NAME=$T/b.sqlite3 exec "$OUT/broker" >>$T/log 2>&1) & BP=$!; S=$(now_ms)
  for _ in $(seq 1 300); do curl -fs -o /dev/null $H/diagnostic/status/heartbeat && { echo "      ready after $(( $(now_ms)-S )) ms"; return 0; }; sleep .1; done; echo FAIL ready; tail -30 $T/log | cut -c1-300; kill $BP; exit 1; }
trap 'kill $BP 2>/dev/null; rm -rf $T' EXIT
start
cli() { "$OUT/client" "$@" --broker-base-url $H; }
S=$(now_ms); "$OUT/client" version >/dev/null; echo "      client version $(( $(now_ms)-S )) ms"
ok publish cli publish $PACT --consumer-app-version 1.0.0 --branch main
same() { curl -fs -H 'Accept: application/hal+json' $H$U >$T/p || return 1; python3 -I -c 'import json,sys
a,b=(json.load(open(p)) for p in sys.argv[1:3])
for i in b["interactions"]: i.pop("_id",None)
sys.exit(a["interactions"]!=b["interactions"])' $PACT $T/p; }
ok "pact read back" same
refuses() { local o; o=$(cli "$@" 2>&1) && return 1; echo "$o"; echo "$o" | grep -q 'Computer says no'; }
ok "can-i-deploy refuses" refuses can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --latest
verify() { local l; l=$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["_links"]["pb:publish-verification-results"]["href"])' $T/p); curl -fs -X POST -H 'Content-Type: application/json' -d '{"success":true,"providerApplicationVersion":"2.0.0"}' "$l" -o /dev/null; }
ok verification verify
ok "can-i-deploy allows" cli can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --version 2.0.0
has() { curl -fs -H 'Accept: text/html' "$H$1" | grep -q "$2"; }
ok "index html" has / $C; ok "pact html (nokogiri/redcarpet path)" has $U 'A request for'; ok "matrix html" has "/matrix/provider/$P/consumer/$C" 2.0.0; ok "hal browser" has /hal-browser/browser.html HAL
assets() { local n=0 r; for r in $(curl -fs -H 'Accept: text/html' $H/ | grep -oE "(href|src)='[^']*\.(css|js)[^']*'" | cut -d"'" -f2); do case $r in http*) return 1;; esac; curl -fs -o /dev/null "$H$r" || return 1; n=$((n+1)); done; echo $n; [ $n -gt 0 ]; }
ok "assets load" assets
echo "      rss $(( $(ps -o rss= -p $BP) / 1024 )) MB, open fds $(lsof -p $BP 2>/dev/null | wc -l | tr -d ' '), unlinked-temp fds $(lsof -p $BP 2>/dev/null | grep -c '/koh\.')"
kill $BP; wait $BP 2>/dev/null; start
ok "pact survives restart" same
ok "verification survives restart" cli can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --version 2.0.0
e=$(grep -ciE 'LoadError|NoMethodError|NameError|Errno::' $T/log); [ "$e" = 0 ] && echo "ok    log clean" || { echo "FAIL  log has $e errors"; FAILED=$((FAILED+1)); grep -iE 'LoadError|NoMethodError|NameError|Errno::' $T/log | head -5 | cut -c1-300; }
echo "      koh temp leftovers: $(ls ${TMPDIR:-/tmp} | grep -c '^koh\.')"
ls -l $OUT/broker $OUT/client | awk '{printf "      %s %.1f MB\n", $NF, $5/1048576}'; for f in broker client; do echo "      $f gz $(gzip -c $OUT/$f | wc -c | awk '{printf "%.1f", $1/1048576}') MB"; done
[ $FAILED = 0 ] && echo "round trip passed" || { echo "round trip: $FAILED failed"; exit 1; }
