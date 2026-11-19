#!/bin/bash
# Broker and client features trace.sh's workload never touches: what tree shaking could break.
# usage: unseen.sh <dir with broker and client>
# Fails if any check fails or the broker logs a load error.
# Optional env, as for examples/pact_broker/roundtrip.sh:
#   PLATFORM  image platform, for when the daemon's default doesn't match the binaries
#   NETWORK   docker network to reach the broker on, for when this script runs in a container itself
#   SUFFIX    added to container and image names, so jobs sharing a daemon don't collide
set -u
OUT=${1:?usage: unseen.sh <dir with broker and client>}; K=$(cd "$(dirname "$0")/.." && pwd); EX=$K/examples/pact_broker; N=koh-un${SUFFIX:-}
PACT=GettingStartedOrderWeb-GettingStartedOrderApi.json; C=GettingStartedOrderWeb; P=GettingStartedOrderApi; B=http://localhost:9292
docker rm -f $N >/dev/null 2>&1
PA=${PLATFORM:+--platform $PLATFORM}
docker build -q $PA -f $K/docker/Dockerfile.out --build-arg APP=broker -t $N-broker "$OUT" >/dev/null || exit 1
docker build -q $PA -f $K/docker/Dockerfile.out --build-arg APP=client -t $N-client0 "$OUT" >/dev/null || exit 1
printf 'FROM %s\nCOPY %s /pacts/\n' $N-client0 $PACT | docker build -q $PA -f - -t $N-client "$EX" >/dev/null || exit 1
if [ -n "${NETWORK:-}" ]; then
  # The broker joins the network this script runs on, and is called by name.
  docker run -d $PA --name $N --network "$NETWORK" --tmpfs /tmp --tmpfs /data -e PACT_BROKER_DATABASE_NAME=/data/b.sqlite3 $N-broker >/dev/null || exit 1
  H=http://$N:9292
else
  docker run -d $PA --name $N -p 127.0.0.1::9292 --tmpfs /tmp --tmpfs /data -e PACT_BROKER_DATABASE_NAME=/data/b.sqlite3 $N-broker >/dev/null || exit 1
  H=http://$(docker port $N 9292 | head -1)          # a free port each run
fi
up=0; for _ in $(seq 1 300); do curl -fs -o /dev/null $H/diagnostic/status/heartbeat && { up=1; break; }; sleep .1; done
[ $up = 1 ] || { echo "FAIL  broker never answered at $H"; docker logs $N 2>&1 | tail -20 | cut -c1-200; docker rm -f $N >/dev/null; exit 1; }
cl() { docker run --rm $PA --network container:$N --tmpfs /tmp $N-client "$@" --broker-base-url $B; }
PASS=0; FAILS=0
t() { local name=$1; shift; if o=$("$@" 2>&1); then PASS=$((PASS+1)); else FAILS=$((FAILS+1)); echo "FAIL  $name: $(echo "$o" | grep -m1 -E 'LoadError|cannot load|Error|error' | cut -c1-150)"; fi; }
get() { curl -fs -o /dev/null -H "Accept: $2" "$H$1"; }
cl publish /pacts/$PACT --consumer-app-version 1.0.0 --branch main --tag prod >/dev/null 2>&1
t create-environment cl create-environment --name qa --display-name QA
t record-deployment cl record-deployment --pacticipant $C --version 1.0.0 --environment test
t record-release cl record-release --pacticipant $C --version 1.0.0 --environment test
t record-undeployment cl record-undeployment --pacticipant $C --environment test
t create-webhook cl create-webhook https://example.invalid --request POST --contract-content-changed --description hook --consumer $C --provider $P
t create-version-tag cl create-version-tag --pacticipant $C --version 1.0.0 --tag extra
t create-or-update-pacticipant cl create-or-update-pacticipant --name Other
t describe-pacticipant cl describe-pacticipant --name $C
t list-pacticipants cl list-pacticipants
t describe-environment-list cl list-environments
t list-latest-pact-versions cl list-latest-pact-versions
t describe-version cl describe-version --pacticipant $C
t json-output cl can-i-deploy --pacticipant $C --version 1.0.0 --to-environment test --output json --retry-while-unknown 0 --dry-run
t pacticipant-branches get /pacticipants/$C/branches application/hal+json
t badge get /pacts/provider/$P/consumer/$C/latest/badge.svg image/svg+xml
t webhooks get /webhooks application/hal+json
t environments get /environments application/hal+json
t metrics get /metrics application/hal+json
t triggered get /pacticipants/$C/versions application/hal+json
t verification-pacts curl -fs -o /dev/null -X POST -H 'Content-Type: application/json' -H 'Accept: application/hal+json' -d '{"consumerVersionSelectors":[{"mainBranch":true}]}' $H/pacts/provider/$P/for-verification
t csv get /groups/$C.csv text/csv
t dashboard get /dashboard application/hal+json
t html-pacticipant get /pacticipants/$C text/html
t network-html get "/pacticipants/$C/network" text/html
e=$(docker logs $N 2>&1 | grep -cE 'LoadError|cannot load')
docker logs $N 2>&1 | grep -E 'LoadError|cannot load' | sort -u | head -8 | cut -c1-170
docker rm -f $N >/dev/null
echo "unseen: $PASS passed, $FAILS failed, $e load errors in broker log"
[ $FAILS = 0 ] && [ $e = 0 ]
