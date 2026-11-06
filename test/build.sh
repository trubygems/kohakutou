#!/bin/bash
# Builds the examples and test apps with the Linux build. Files go in and out with docker cp, as a job
# may run in a container whose paths the daemon can't see.
# usage: build.sh <out dir> [app...]    Builds every app unless some are named.
# Optional env:
#   PLATFORM    image platform (linux/arm64)
#   RUBY_IMAGE  the image from docker/Dockerfile.ruby (kohakutou-ruby:4.0-arm64), which fixes the Ruby version
#   GEMS_VOLUME a docker volume that keeps installed gems between runs, for local use
#   SUFFIX      added to the container's name, so runs sharing a daemon don't collide
set -eu
OUT=${1:?usage: build.sh <out dir> [app...]}; shift
K=$(cd "$(dirname "$0")/.." && pwd)
PLATFORM=${PLATFORM:-linux/arm64}; RUBY_IMAGE=${RUBY_IMAGE:-kohakutou-ruby:4.0-arm64}
C=koh-test-build${SUFFIX:-}
STAGE=$(mktemp -d); trap 'rm -rf "$STAGE"; docker rm -f "$C" >/dev/null 2>&1 || true' EXIT
# Both sets of apps side by side, as build.sh expects. pact_broker is built by platform/linux/prepare.sh.
for d in "$K"/examples/*/ "$K"/test/apps/*/; do
  [ -f "$d/koh.gems" ] && cp -R "$d" "$STAGE/$(basename "$d")"
done
docker rm -f "$C" >/dev/null 2>&1 || true
MOUNT=(); [ -n "${GEMS_VOLUME:-}" ] && MOUNT=(-v "$GEMS_VOLUME:/gems")
docker create --platform "$PLATFORM" --name "$C" -e ONLY="$*" ${MOUNT[@]+"${MOUNT[@]}"} "$RUBY_IMAGE" sh /test/inner.sh >/dev/null
sh "$K/platform/linux/copy-in.sh" "$C"
docker cp -q "$K/test" "$C:/test"
docker cp -q "$STAGE" "$C:/apps"
docker start -a "$C"
mkdir -p "$OUT"
docker cp -q "$C:/out/." "$OUT/"
