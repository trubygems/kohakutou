#!/bin/bash
# Traces which packed files the broker and client look up during the round trip's workload.
# usage: trace.sh <dir with broker and client> <dir for broker.list and client.list>
set -u
OUT=$1; LISTS=$2; mkdir -p "$LISTS"; K=$(cd "$(dirname "$0")/.." && pwd); EX=$K/examples/pact_broker
PACT=GettingStartedOrderWeb-GettingStartedOrderApi.json; C=GettingStartedOrderWeb; P=GettingStartedOrderApi
H=http://127.0.0.1:19294; U=/pacts/provider/$P/consumer/$C/latest
docker rm -f koh-tr >/dev/null 2>&1
docker build -q -f $K/docker/Dockerfile.out --build-arg APP=broker -t koh-tr-broker "$OUT" >/dev/null
docker build -q -f $K/docker/Dockerfile.out --build-arg APP=client -t koh-tr-client0 "$OUT" >/dev/null
printf 'FROM koh-tr-client0\nCOPY %s /pacts/\n' $PACT | docker build -q -f - -t koh-tr-client "$EX" >/dev/null
docker run -d --name koh-tr -p 127.0.0.1:19294:9292 --tmpfs /tmp --tmpfs /data -e KOH_TRACE=1 -e PACT_BROKER_DATABASE_NAME=/data/b.sqlite3 koh-tr-broker >/dev/null
for _ in $(seq 1 300); do curl -fs -o /dev/null $H/diagnostic/status/heartbeat && break; sleep .1; done
T=$(mktemp); cl() { docker run --rm --network container:koh-tr --tmpfs /tmp -e KOH_TRACE=1 koh-tr-client "$@" 2>>$T >/dev/null; }
B=http://localhost:9292
cl version
cl publish /pacts/$PACT --consumer-app-version 1.0.0 --branch main --broker-base-url $B
curl -fs -H 'Accept: application/hal+json' $H$U > $T.pact
cl can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --latest --broker-base-url $B
l=$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["_links"]["pb:publish-verification-results"]["href"])' $T.pact)
curl -fs -X POST -H 'Content-Type: application/json' -d '{"success":true,"providerApplicationVersion":"2.0.0"}' "${l/http:\/\/localhost:9292/$H}" -o /dev/null
cl can-i-deploy --pacticipant $C --version 1.0.0 --pacticipant $P --version 2.0.0 --broker-base-url $B
for p in / $U /matrix/provider/$P/consumer/$C /hal-browser/browser.html; do curl -fs -H 'Accept: text/html' "$H$p" > $T.html
  for r in $(grep -oE "(href|src)='[^']*\.(css|js)[^']*'" $T.html | cut -d"'" -f2); do curl -fs -o /dev/null "$H$r"; done; done
curl -fs -o /dev/null $H/stylesheets/pact.css
docker restart koh-tr >/dev/null; sleep 2; docker logs koh-tr 2>&1 | sed -n "s/^VFS[A-Z]* //p" | sort -u > "$LISTS/broker.list"; docker rm -f koh-tr >/dev/null
sed -n "s/^VFS[A-Z]* //p" $T | sort -u > "$LISTS/client.list"; rm -f $T $T.pact $T.html; wc -l "$LISTS"/*.list
