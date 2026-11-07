#!/bin/bash
# End-to-end check of the broker and client binaries, each alone in a FROM scratch image.
# usage: roundtrip.sh <dir holding the broker and client binaries>
# Needs docker, curl and python3 on the host.
# Optional env:
#   PLATFORM  image platform, for when the daemon's default doesn't match the binaries (linux/amd64)
#   NETWORK   docker network to reach the broker on, for when this script runs in a container itself
#   SUFFIX    added to container, image and volume names, so runs sharing a daemon don't collide
set -u
OUT=${1:?usage: roundtrip.sh <dir holding the broker and client binaries>}
HERE=$(cd "$(dirname "$0")" && pwd)
DOCKERFILE=$HERE/../../docker/Dockerfile.out
PACT=GettingStartedOrderWeb-GettingStartedOrderApi.json
CONSUMER=GettingStartedOrderWeb
PROVIDER=GettingStartedOrderApi
PORT=${PORT:-19292}
SUFFIX=${SUFFIX:-}
PACT_URL=/pacts/provider/$PROVIDER/consumer/$CONSUMER/latest
BROKER=koh-rt-broker$SUFFIX
VOLUME=koh-rt-data$SUFFIX
BROKER_IMAGE=koh-broker$SUFFIX
CLIENT_IMAGE=koh-client$SUFFIX
PLATFORM_ARG=${PLATFORM:+--platform $PLATFORM}
if [ -n "${NETWORK:-}" ]; then
  HOST=http://$BROKER:9292
  BROKER_NET="--network $NETWORK"
else
  HOST=http://127.0.0.1:$PORT
  BROKER_NET="-p 127.0.0.1:$PORT:9292"
fi
FAILED=0

now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time()*1000'; }
pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; FAILED=$((FAILED + 1)); }
expect_ok() { local name=$1; shift; if "$@" > /tmp/koh-rt.$$ 2>&1; then pass "$name"; else fail "$name"; cut -c1-300 /tmp/koh-rt.$$ | tail -15; fi; }

cleanup() { docker rm -f $BROKER >/dev/null 2>&1; docker volume rm $VOLUME >/dev/null 2>&1; rm -f /tmp/koh-rt.$$; }
trap cleanup EXIT
cleanup

docker build -q $PLATFORM_ARG -f "$DOCKERFILE" --build-arg APP=broker -t $BROKER_IMAGE "$OUT" >/dev/null || exit 1
docker build -q $PLATFORM_ARG -f "$DOCKERFILE" --build-arg APP=client -t $CLIENT_IMAGE "$OUT" >/dev/null || exit 1
# The pact goes in the image: a bind mount needs a path the daemon can see, which CI may not have.
printf 'FROM %s\nCOPY %s /pacts/\n' $CLIENT_IMAGE $PACT | docker build -q $PLATFORM_ARG -f - -t $CLIENT_IMAGE "$HERE" >/dev/null || exit 1

start_broker() {
  docker run -d $PLATFORM_ARG --name $BROKER $BROKER_NET --tmpfs /tmp -v $VOLUME:/data \
    -e PACT_BROKER_DATABASE_NAME=/data/broker.sqlite3 $BROKER_IMAGE >/dev/null || exit 1
  local start; start=$(now_ms)
  # A generous limit, as other jobs may be compiling on this daemon: a first start usually takes 5-8 s.
  for _ in $(seq 1 1200); do
    if curl -fs -o /dev/null $HOST/diagnostic/status/heartbeat; then
      echo "      broker ready after $(( $(now_ms) - start )) ms"; return 0
    fi
    sleep 0.1
  done
  fail "broker became ready"; docker logs $BROKER 2>&1 | tail -30 | cut -c1-300; exit 1
}

client() { docker run --rm $PLATFORM_ARG --network container:$BROKER --tmpfs /tmp $CLIENT_IMAGE "$@"; }

start_broker
expect_ok "heartbeat" curl -fs $HOST/diagnostic/status/heartbeat

start=$(now_ms); client version >/dev/null 2>&1; echo "      client version took $(( $(now_ms) - start )) ms, docker run included"

expect_ok "client publishes the pact" client publish /pacts/$PACT --consumer-app-version 1.0.0 --branch main --broker-base-url http://localhost:9292

same_interactions() {
  curl -fs -H 'Accept: application/hal+json' $HOST$PACT_URL > /tmp/koh-rt.$$.pact || return 1
  python3 -I - "$HERE/$PACT" /tmp/koh-rt.$$.pact <<'EOF'
import json, sys
a, b = (json.load(open(p)) for p in sys.argv[1:3])
for i in b["interactions"]: i.pop("_id", None)  # the broker adds this to each interaction
sys.exit(0 if a["interactions"] == b["interactions"] and b["consumer"]["name"] == a["consumer"]["name"] else 1)
EOF
}
expect_ok "pact read back has the same interactions" same_interactions

# A crash also exits non-zero, so look for the refusal itself.
refuses() { local out; if out=$(client "$@" 2>&1); then echo "$out"; return 1; fi; echo "$out"; echo "$out" | grep -q 'Computer says no'; }
expect_ok "can-i-deploy refuses before verification" refuses can-i-deploy --pacticipant $CONSUMER --version 1.0.0 --pacticipant $PROVIDER --latest --broker-base-url http://localhost:9292

publish_verification() {
  local link
  link=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["_links"]["pb:publish-verification-results"]["href"])' /tmp/koh-rt.$$.pact) || return 1
  curl -fs -X POST -H 'Content-Type: application/json' -d '{"success":true,"providerApplicationVersion":"2.0.0"}' \
    "${link/http:\/\/localhost:9292/$HOST}" -o /dev/null
}
expect_ok "verification result is accepted" publish_verification
expect_ok "can-i-deploy allows after verification" client can-i-deploy --pacticipant $CONSUMER --version 1.0.0 --pacticipant $PROVIDER --version 2.0.0 --broker-base-url http://localhost:9292

# These pages go through the HTML renderers and read files from the packed gems.
html_has() { curl -fs -H 'Accept: text/html' "$HOST$1" | grep -q "$2"; }
expect_ok "index page lists the pact" html_has / $CONSUMER
expect_ok "pact page renders the interactions as HTML" html_has $PACT_URL 'A request for'
expect_ok "matrix page renders" html_has "/matrix/provider/$PROVIDER/consumer/$CONSUMER" 2.0.0
expect_ok "HAL browser is served from the packed gem" html_has /hal-browser/browser.html 'HAL'
expect_ok "stylesheet is served from the packed gem" curl -fs -o /dev/null $HOST/stylesheets/pact.css

# A browser refuses assets from another host under the broker's CSP, so they must follow the request's.
assets_load() {
  local page refs=0 ref
  page=$(curl -fs -H 'Accept: text/html' $HOST/) || return 1
  for ref in $(echo "$page" | grep -oE "(href|src)='[^']*\.(css|js)[^']*'" | cut -d"'" -f2); do
    case "$ref" in http*) echo "absolute asset link: $ref"; return 1 ;; esac
    curl -fs -o /dev/null "$HOST$ref" || { echo "failed: $ref"; return 1; }
    refs=$((refs + 1))
  done
  echo "$refs assets"; [ $refs -gt 0 ]
}
expect_ok "index page assets load from the requested host" assets_load

echo "      broker memory: $(docker stats --no-stream --format '{{.MemUsage}}' $BROKER)"

docker rm -f $BROKER >/dev/null
start_broker
expect_ok "pact survives a broker restart" same_interactions
expect_ok "verification survives a broker restart" client can-i-deploy --pacticipant $CONSUMER --version 1.0.0 --pacticipant $PROVIDER --version 2.0.0 --broker-base-url http://localhost:9292

errors=$(docker logs $BROKER 2>&1 | grep -ciE 'LoadError|NoMethodError|NameError|Errno::' )
if [ "$errors" = 0 ]; then pass "broker log has no load or VFS errors"; else fail "broker log has $errors errors"; docker logs $BROKER 2>&1 | grep -iE 'LoadError|NoMethodError|NameError|Errno::' | head -5 | cut -c1-300; fi

rm -f /tmp/koh-rt.$$.pact
echo
ls -l "$OUT/broker" "$OUT/client" | awk '{printf "      %s %.1f MB\n", $NF, $5/1048576}'
if [ $FAILED = 0 ]; then echo "round trip passed"; else echo "round trip: $FAILED failed"; exit 1; fi
