#!/bin/bash
# Native round trip of the Windows binaries in an MSYS2 shell, in the shape of ../macos/roundtrip.sh
OUT=${1:?usage: roundtrip.sh <dir holding broker.exe and client.exe>}; HERE=$(cd "$(dirname "$0")/../../examples/pact_broker" && pwd -W); PACT=$HERE/GettingStartedOrderWeb-GettingStartedOrderApi.json
RUBY=${RUBY:-$HOME/koh/ruby/bin/ruby}
C=GettingStartedOrderWeb; P=GettingStartedOrderApi; PORT=${PORT:-19393}; H=http://127.0.0.1:$PORT; U=/pacts/provider/$P/consumer/$C/latest
T=$(mktemp -d); W=$(cygpath -m $T); FAILED=0; now_ms() { date +%s%3N; }
ok() { if "${@:2}" >$T/o 2>&1; then echo "ok    $1"; else echo "FAIL  $1"; FAILED=$((FAILED+1)); cut -c1-300 $T/o | tail -12; fi; }
stop() { taskkill //F //IM broker.exe >/dev/null 2>&1; sleep 1; }
start() { (cd $T; PORT=$PORT PACT_BROKER_DATABASE_NAME=$W/b.sqlite3 exec "$OUT/broker.exe" >>$T/log 2>&1) & S=$(now_ms)
  for _ in $(seq 1 600); do curl -fs -o /dev/null $H/diagnostic/status/heartbeat && { echo "      ready after $(( $(now_ms)-S )) ms"; return 0; }; sleep .1; done; echo FAIL ready; tail -30 $T/log | cut -c1-300; stop; exit 1; }
trap 'stop; rm -rf $T' EXIT
stop; start
cli() { "$OUT/client.exe" "$@" --broker-base-url $H; }
S=$(now_ms); "$OUT/client.exe" version >/dev/null; echo "      client version $(( $(now_ms)-S )) ms"
ok publish cli publish $PACT --consumer-app-version 1.0.0 --branch main
same() { curl -fs -H 'Accept: application/hal+json' $H$U >$T/p || return 1; $RUBY -rjson -e 'a,b=ARGV.map{|f|JSON.parse(File.read(f))}; b["interactions"].each{|i|i.delete("_id")}; exit(a["interactions"]==b["interactions"])' $PACT $W/p; }
ok "pact read back" same
refuses() { local o; o=$(cli "$@" 2>&1) && return 1; echo "$o"; echo "$o" | grep -q 'Computer says no'; }
ok "can-i-deploy refuses" refuses can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --latest
verify() { local l; l=$($RUBY -rjson -e 'print JSON.parse(File.read(ARGV[0]))["_links"]["pb:publish-verification-results"]["href"]' $W/p); curl -fs -X POST -H 'Content-Type: application/json' -d '{"success":true,"providerApplicationVersion":"2.0.0"}' "$l" -o /dev/null; }
ok verification verify
ok "can-i-deploy allows" cli can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --version 2.0.0
has() { curl -fs -H 'Accept: text/html' "$H$1" | grep -q "$2"; }
ok "index html" has / $C; ok "pact html (nokogiri/redcarpet path)" has $U 'A request for'; ok "matrix html" has "/matrix/provider/$P/consumer/$C" 2.0.0; ok "hal browser" has /hal-browser/browser.html HAL
assets() { local n=0 r; for r in $(curl -fs -H 'Accept: text/html' $H/ | grep -oE "(href|src)='[^']*\.(css|js)[^']*'" | cut -d"'" -f2); do case $r in http*) return 1;; esac; curl -fs -o /dev/null "$H$r" || return 1; n=$((n+1)); done; echo $n; [ $n -gt 0 ]; }
ok "assets load" assets
PS=$(tasklist //FI "IMAGENAME eq broker.exe" //FO CSV //NH | head -1 | cut -d'"' -f10); echo "      memory $PS, koh temp files open $(ls "$(cygpath -u "$TEMP")" | grep -c '^koh-.*\.tmp$')"
stop; start
ok "pact survives restart" same
ok "verification survives restart" cli can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --version 2.0.0
e=$(grep -ciE 'LoadError|NoMethodError|NameError|Errno::' $T/log); [ "$e" = 0 ] && echo "ok    log clean" || { echo "FAIL  log has $e errors"; FAILED=$((FAILED+1)); grep -iE 'LoadError|NoMethodError|NameError|Errno::' $T/log | head -5 | cut -c1-300; }
stop; echo "      koh temp leftovers: $(ls "$(cygpath -u "$TEMP")" | grep -c '^koh-.*\.tmp$')"
ls -l $OUT/broker.exe $OUT/client.exe | awk '{printf "      %s %.1f MB\n", $NF, $5/1048576}'; for f in broker client; do echo "      $f gz $(gzip -c $OUT/$f.exe | wc -c | awk '{printf "%.1f", $1/1048576}') MB"; done
[ $FAILED = 0 ] && echo "round trip passed" || { echo "round trip: $FAILED failed"; exit 1; }
