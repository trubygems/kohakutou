#!/bin/bash
# Runs one packager's broker and client through the same checks, and records what they cost.
#   check.sh <name> docker <image> "<broker command>" "<client command>"
#   check.sh <name> native "<broker command>" "<client command>"
# A docker image needs the pact at /pacts and must hold nothing the app could lean on. Results go to
# $RESULTS/<name>.json, with RESULTS defaulting to ./results. Needs docker, curl and python3 on the host.
set -u
NAME=$1; MODE=$2; shift 2
HERE=$(cd "$(dirname "$0")" && pwd); PACT_SRC=$HERE/../examples/pact_broker/GettingStartedOrderWeb-GettingStartedOrderApi.json
RESULTS=${RESULTS:-$HERE/results}; mkdir -p "$RESULTS"
C=GettingStartedOrderWeb; P=GettingStartedOrderApi; U=/pacts/provider/$P/consumer/$C/latest; B=http://localhost:9292
PASS=0; FAILS=(); T=$(mktemp -d); LOG=$RESULTS/$NAME.log; : > "$LOG"
now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time()*1000'; }
median() { sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }
if [ "$MODE" = docker ]; then
  IMAGE=$1; BROKER_CMD=$2; CLIENT_CMD=$3; PORT=${PORT:-$((19400 + $(printf %s "$NAME" | cksum | cut -d" " -f1) % 400))}; H=http://127.0.0.1:$PORT; PACT=/pacts/${PACT_SRC##*/}
  CT=koh-cmp-$NAME; VOL=koh-cmp-$NAME
  start_broker() { docker run -d --name $CT -p 127.0.0.1:$PORT:9292 --tmpfs /tmp:exec,size=2g -v $VOL:/data -e PORT=9292 \
      -e PACT_BROKER_DATABASE_NAME=/data/b.sqlite3 ${EXTRA_DOCKER[@]+"${EXTRA_DOCKER[@]}"} "$IMAGE" $BROKER_CMD >/dev/null; }
  stop_broker() { docker logs $CT >> "$LOG" 2>&1; docker rm -f $CT >/dev/null 2>&1; }
  cl() { docker exec $CT $CLIENT_CMD "$@" --broker-base-url $B; }
  cl_bare() { docker exec $CT $CLIENT_CMD "$@"; }
  # Read from /proc inside the container, as the image has no ps. Includes this shell, about 1 MB.
  rss_mb() { docker exec $CT sh -c 'for f in /proc/[0-9]*/status; do while read k v u; do [ "$k" = VmRSS: ] && echo $v; done < $f; done' 2>/dev/null | awk '{s+=$1} END {printf "%d", s/1024}'; }
  temp_mb() { docker exec $CT sh -c 'du -sk /tmp 2>/dev/null' | awk '{printf "%.1f", $1/1024}'; }
  home_mb() { docker exec $CT sh -c 'du -sk "$HOME" 2>/dev/null' | awk '{printf "%.1f", $1/1024}'; }
  cleanup() { docker rm -f $CT >/dev/null 2>&1; docker volume rm $VOL >/dev/null 2>&1; rm -rf "$T"; }
  EXTRA_DOCKER=(); [ -n "${DOCKER_ARGS:-}" ] && read -ra EXTRA_DOCKER <<< "$DOCKER_ARGS"
else
  BROKER_CMD=$1; CLIENT_CMD=$2; PORT=${PORT:-19401}; H=http://127.0.0.1:$PORT; PACT=$PACT_SRC; B=$H
  mkdir -p "$T/tmp" "$T/home"; RUNENV=(env TMPDIR="$T/tmp" HOME="$T/home" PATH=/usr/bin:/bin)
  start_broker() { (cd "$T"; exec "${RUNENV[@]}" PORT=$PORT PACT_BROKER_DATABASE_NAME="$T/b.sqlite3" $BROKER_CMD >>"$LOG" 2>&1) & BP=$!; }
  stop_broker() { pkill -P $BP 2>/dev/null; kill $BP 2>/dev/null; wait $BP 2>/dev/null; sleep 0.5; }
  cl() { "${RUNENV[@]}" $CLIENT_CMD "$@" --broker-base-url $B; }
  cl_bare() { "${RUNENV[@]}" $CLIENT_CMD "$@"; }
  rss_mb() { local kids; kids=$(pgrep -P $BP | tr '\n' ' '); ps -o rss= -p $BP $kids 2>/dev/null | awk '{s+=$1} END {printf "%d", s/1024}'; }
  temp_mb() { du -sk "$T/tmp" | awk '{printf "%.1f", $1/1024}'; }
  home_mb() { du -sk "$T/home" | awk '{printf "%.1f", $1/1024}'; }
  cleanup() { [ -n "${BP:-}" ] && stop_broker; rm -rf "$T"; }
fi
trap cleanup EXIT; cleanup; mkdir -p "$T/tmp" "$T/home"
wait_ready() { local s; s=$(now_ms); for _ in $(seq 1 1200); do
    curl -fs -o /dev/null $H/diagnostic/status/heartbeat && { echo $(( $(now_ms)-s )); return 0; }; sleep 0.05; done; return 1; }
t() { local n=$1; shift; if "$@" >"$T/o" 2>&1; then PASS=$((PASS+1)); echo "ok    $n"; else FAILS+=("$n"); echo "FAIL  $n"; { echo "== $n"; cut -c1-300 "$T/o" | tail -15; } >> "$LOG"; fi; }
get() { curl -fs -o /dev/null -H "Accept: $2" "$H$1"; }
has() { curl -fs -H 'Accept: text/html' "$H$1" | grep -q "$2"; }
same() { curl -fs -H 'Accept: application/hal+json' $H$U >"$T/p" || return 1; python3 -I -c 'import json,sys
a,b=(json.load(open(p)) for p in sys.argv[1:3])
for i in b["interactions"]: i.pop("_id",None)
sys.exit(a["interactions"]!=b["interactions"])' "$PACT_SRC" "$T/p"; }
refuses() { local o; o=$(cl "$@" 2>&1) && return 1; echo "$o"; echo "$o" | grep -q 'Computer says no'; }
verified() { local l; l=$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["_links"]["pb:publish-verification-results"]["href"])' "$T/p") || return 1
  curl -fs -X POST -H 'Content-Type: application/json' -d '{"success":true,"providerApplicationVersion":"2.0.0"}' "${l/$B/$H}" -o /dev/null; }
assets() { local n=0 r; for r in $(curl -fs -H 'Accept: text/html' $H/ | grep -oE "(href|src)='[^']*\.(css|js)[^']*'" | cut -d"'" -f2); do case $r in http*) return 1;; esac; curl -fs -o /dev/null "$H$r" || return 1; n=$((n+1)); done; [ $n -gt 0 ]; }

start_broker; FIRST=$(wait_ready) || { FIRST=; FAILS+=("broker starts"); stop_broker; BP=; }
if [ -n "$FIRST" ]; then
  COLD=$( s=$(now_ms); cl_bare version >/dev/null 2>&1; echo $(( $(now_ms)-s )) )
  t "client runs" cl_bare version
  CLIENT_MS=$(for _ in 1 2 3 4 5; do s=$(now_ms); cl_bare version >/dev/null 2>&1; echo $(( $(now_ms)-s )); done | median)
  # The round trip
  t publish cl publish $PACT --consumer-app-version 1.0.0 --branch main --tag prod
  t "pact read back" same
  t "can-i-deploy refuses" refuses can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --latest
  t "verification accepted" verified
  t "can-i-deploy allows" cl can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --version 2.0.0
  t "index html" has / $C
  t "pact html" has $U 'A request for'
  t "matrix html" has "/matrix/provider/$P/consumer/$C" 2.0.0
  t "hal browser" has /hal-browser/browser.html HAL
  t "stylesheet" curl -fs -o /dev/null $H/stylesheets/pact.css
  t "assets load" assets
  # Features the round trip never touches, which is what a packager's dependency guessing can miss.
  t create-environment cl create-environment --name qa --display-name QA
  cl create-environment --name test --display-name Test >/dev/null 2>&1
  t record-deployment cl record-deployment --pacticipant $C --version 1.0.0 --environment test
  t record-release cl record-release --pacticipant $C --version 1.0.0 --environment test
  t record-undeployment cl record-undeployment --pacticipant $C --environment test
  t create-webhook cl create-webhook https://example.invalid --request POST --contract-content-changed --description hook --consumer $C --provider $P
  t create-version-tag cl create-version-tag --pacticipant $C --version 1.0.0 --tag extra
  t create-or-update-pacticipant cl create-or-update-pacticipant --name Other
  t describe-pacticipant cl describe-pacticipant --name $C
  t list-pacticipants cl list-pacticipants
  t list-environments cl list-environments
  t list-latest-pact-versions cl list-latest-pact-versions
  t describe-version cl describe-version --pacticipant $C
  t json-output cl can-i-deploy --pacticipant $C --version 1.0.0 --to-environment test --output json --retry-while-unknown 0 --dry-run
  t pacticipant-branches get /pacticipants/$C/branches application/hal+json
  t badge get /pacts/provider/$P/consumer/$C/latest/badge.svg image/svg+xml
  t webhooks get /webhooks application/hal+json
  t environments get /environments application/hal+json
  t metrics get /metrics application/hal+json
  t versions get /pacticipants/$C/versions application/hal+json
  t verification-pacts curl -fs -o /dev/null -X POST -H 'Content-Type: application/json' -H 'Accept: application/hal+json' -d '{"consumerVersionSelectors":[{"mainBranch":true}]}' $H/pacts/provider/$P/for-verification
  t csv get /groups/$C.csv text/csv
  t dashboard get /dashboard application/hal+json
  t html-pacticipant get /pacticipants/$C text/html
  t network-html get "/pacticipants/$C/network" text/html
  RSS=$(rss_mb); TEMP=$(temp_mb); HOMEMB=$(home_mb)
  stop_broker; start_broker; RESTART=$(wait_ready) || { RESTART=; FAILS+=("broker restarts"); }
  [ -n "$RESTART" ] && { t "pact survives restart" same; t "verification survives restart" cl can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --version 2.0.0; }
  sleep 0.3; stop_broker
fi
LOADERR=$(grep -cE 'LoadError|cannot load such file' "$LOG"); [ "$LOADERR" = 0 ] && PASS=$((PASS+1)) || FAILS+=("no load errors in the log")
python3 -I - "$RESULTS/$NAME.json" "$NAME" "$PASS" "${FIRST:-}" "${RESTART:-}" "${COLD:-}" "${CLIENT_MS:-}" "${RSS:-}" "${TEMP:-}" "${HOMEMB:-}" "${FAILS[@]+"${FAILS[@]}"}" <<'PY'
import json,sys
f,n,p,first,re,cold,cl,rss,temp,home,*fails=sys.argv[1:]
num=lambda x: float(x) if x else None
json.dump({"name":n,"passed":int(p),"failed":len(fails),"failures":fails,"first_start_ms":num(first),"restart_ms":num(re),"client_cold_ms":num(cold),"client_ms":num(cl),"broker_rss_mb":num(rss),"tmp_mb":num(temp),"home_mb":num(home)},open(f,"w"),indent=1)
PY
echo; echo "$NAME: $PASS passed, ${#FAILS[@]} failed; first start ${FIRST:-?} ms, restart ${RESTART:-?} ms, client ${CLIENT_MS:-?} ms, broker ${RSS:-?} MB, /tmp ${TEMP:-?} MB, home ${HOMEMB:-?} MB"
[ ${#FAILS[@]} = 0 ]
