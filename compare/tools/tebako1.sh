#!/bin/bash
# Tebako v1, the Ruby gem, now end of life, in its own build image. 4.0.6 is the newest Ruby it offers.
# It builds from source, as its prebuilt arm64 runtime fails while unpacking itself.
TARGET_LIBS=${TARGET_LIBS:-libyaml-0-2}; TOOL=${TOOL:-tebako1}; . "$(dirname "$0")/../lib.sh"
INNER='set -e
gem install --no-document tebako -v 0.15.9 >/dev/null
cp -r /src /work; cd /work
tebako setup -R 4.0.6
tebako press -r /work -e bin/$APP -R 4.0.6 -m ${TEBAKO_MODE:-bundle} --runtime=source -o /pkg/$APP'
pkg() { docker run --rm --platform "$PLATFORM" -v "$CMP/apps/$1:/src:ro" -v "$OUT/$1:/pkg" -v koh-cmp-tebako1-cache:/root/.tebako \
  -e APP="$1" ghcr.io/tamatebako/tebako-ubuntu-20.04:latest bash -c "$INNER"; }
mkdir -p "$OUT/broker" "$OUT/client"
build() { pkg client && pkg broker; }
timed build_s build > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; exit 1; }
measure; bare_image
"$CMP/check.sh" tebako1 docker koh-cmp-tebako1 /opt/broker/broker /opt/client/client
