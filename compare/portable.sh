#!/bin/bash
# Does a tool's output also run on a libc it wasn't built for? check.sh's image is Debian, this is Alpine.
# usage: portable.sh <tool> [image]. Prints the tool, then whether the client and the broker came up.
set -u
T=$1; IMG=${2:-alpine:3.22}; D=$(cd "$(dirname "$0")" && pwd)/out/$T
printf 'FROM %s\nCOPY broker /opt/broker\nCOPY client /opt/client\n' "$IMG" | docker build -q -t "koh-cmp-$T-alpine" -f - "$D" >/dev/null
c=no; b=no
docker run --rm --tmpfs /tmp:exec "koh-cmp-$T-alpine" /opt/client/client version >/dev/null 2>&1 && c=yes
docker rm -f "koh-port-$T" >/dev/null 2>&1
docker run -d --name "koh-port-$T" --tmpfs /tmp:exec -e PORT=9292 -e PACT_BROKER_DATABASE_NAME=/tmp/b.sqlite3 "koh-cmp-$T-alpine" /opt/broker/broker >/dev/null 2>&1
for _ in $(seq 1 60); do docker exec "koh-port-$T" wget -q -O /dev/null http://127.0.0.1:9292/diagnostic/status/heartbeat 2>/dev/null && { b=yes; break; }; sleep 1; [ "$(docker inspect -f '{{.State.Running}}' "koh-port-$T" 2>/dev/null)" = true ] || break; done
docker rm -f "koh-port-$T" >/dev/null 2>&1
printf '%s\tclient=%s\tbroker=%s\n' "$T" "$c" "$b"
