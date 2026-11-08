#!/bin/bash
# Broker and client features trace.sh's workload never touches: native build of experiments/unseen.sh.
# Runs the same 24 broker/client checks against native broker and client binaries, without Docker.
# Usage: bash experiments/unseen-native.sh <dir with broker and client>
set -u
OUT=$1
K=$(cd "$(dirname "$0")/.." && pwd)
PORT=${PORT:-19295}
H=http://127.0.0.1:$PORT
C=GettingStartedOrderWeb; P=GettingStartedOrderApi
if command -v cygpath >/dev/null 2>&1; then
  PACT=$(cygpath -m "$K/examples/pact_broker/GettingStartedOrderWeb-GettingStartedOrderApi.json")
else
  PACT="$K/examples/pact_broker/GettingStartedOrderWeb-GettingStartedOrderApi.json"
fi
ext=
if command -v cygpath >/dev/null 2>&1; then ext=.exe; fi
BROKER="$OUT/broker$ext"
CLIENT="$OUT/client$ext"
STAGE=$(mktemp -d)
T=$STAGE
LOG=$T/broker.log
if command -v cygpath >/dev/null 2>&1; then DB=$(cygpath -m "$T/b.sqlite3"); else DB="$T/b.sqlite3"; fi
BP=
trap 'rm -rf "$STAGE" 2>/dev/null; kill "$BP" 2>/dev/null; if command -v taskkill >/dev/null 2>&1; then taskkill //F //IM "broker$ext" >/dev/null 2>&1; fi' EXIT

start() {
  rm -f "$LOG"
  (cd "$T" && PORT=$PORT PACT_BROKER_DATABASE_NAME="$DB" exec "$BROKER" >>"$LOG" 2>&1) &
  BP=$!
  for _ in $(seq 1 300); do curl -fs -o /dev/null "$H/diagnostic/status/heartbeat" && return 0; sleep .1; done
  echo "FAIL ready"; tail -20 "$LOG" | cut -c1-180; exit 1
}
start

cl() { "$CLIENT" "$@" --broker-base-url "$H"; }
PASS=0; FAILS=0
t() { local name=$1; shift; if o=$("$@" 2>&1); then PASS=$((PASS+1)); else FAILS=$((FAILS+1)); echo "FAIL  $name: $(echo "$o" | grep -m1 -E 'LoadError|cannot load|Error|error' | cut -c1-150)"; fi; }
get() { curl -fs -o /dev/null -H "Accept: $2" "$H$1"; }
cl publish "$PACT" --consumer-app-version 1.0.0 --branch main --tag prod >/dev/null 2>&1
t create-environment cl create-environment --name qa --display-name QA
t record-deployment cl record-deployment --pacticipant "$C" --version 1.0.0 --environment test
t record-release cl record-release --pacticipant "$C" --version 1.0.0 --environment test
t record-undeployment cl record-undeployment --pacticipant "$C" --environment test
t create-webhook cl create-webhook https://example.invalid --request POST --contract-content-changed --description hook --consumer "$C" --provider "$P"
t create-version-tag cl create-version-tag --pacticipant "$C" --version 1.0.0 --tag extra
t create-or-update-pacticipant cl create-or-update-pacticipant --name Other
t describe-pacticipant cl describe-pacticipant --name "$C"
t list-pacticipants cl list-pacticipants
t describe-environment-list cl list-environments
t list-latest-pact-versions cl list-latest-pact-versions
t describe-version cl describe-version --pacticipant "$C"
t json-output cl can-i-deploy --pacticipant "$C" --version 1.0.0 --to-environment test --output json --retry-while-unknown 0 --dry-run
t pacticipant-branches get "/pacticipants/$C/branches" application/hal+json
t badge get "/pacts/provider/$P/consumer/$C/latest/badge.svg" image/svg+xml
t webhooks get /webhooks application/hal+json
t environments get /environments application/hal+json
t metrics get /metrics application/hal+json
t triggered get "/pacticipants/$C/versions" application/hal+json
t verification-pacts curl -fs -o /dev/null -X POST -H 'Content-Type: application/json' -H 'Accept: application/hal+json' -d '{"consumerVersionSelectors":[{"mainBranch":true}]}' "$H/pacts/provider/$P/for-verification"
t csv get "/groups/$C.csv" text/csv
t dashboard get /dashboard application/hal+json
t html-pacticipant get "/pacticipants/$C" text/html
t network-html get "/pacticipants/$C/network" text/html
e=$(grep -ciE 'LoadError|cannot load' "$LOG" 2>/dev/null || echo 0)
echo "unseen-native: $PASS passed, $FAILS failed, $e load errors in broker log"
kill "$BP" 2>/dev/null || true
wait "$BP" 2>/dev/null || true
if [ "$FAILS" = 0 ] && [ "$e" = 0 ]; then exit 0; else exit 1; fi
EOF