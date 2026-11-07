#!/bin/bash
# Runs the koh binary from the runtime layer in a bare Alpine, as an unprivileged user, on apps it should package and
# apps it should refuse. Binaries go to <out dir> as <app>-tool for run.sh, which runs them alone.
# usage: tool.sh <out dir>
# Optional env: PLATFORM, KOH_IMAGE_RUNTIME and SUFFIX, as in build.sh.
set -eu
OUT=${1:?usage: tool.sh <out dir>}
K=$(cd "$(dirname "$0")/.." && pwd)
export PLATFORM=${PLATFORM:-linux/arm64}
if [ -z "${KOH_IMAGE_RUNTIME:-}" ]; then
  vars=$("$K/docker/layers.sh" ensure runtime) || exit 1
  # shellcheck disable=SC2086
  export $vars
fi
C=koh-test-tool${SUFFIX:-}; R=""
T=$(mktemp -d); trap 'rm -rf "$T"; docker rm -f "$C" ${R:+"$R"} >/dev/null 2>&1 || true' EXIT
R=$(docker create --platform "$PLATFORM" "$KOH_IMAGE_RUNTIME" /koh)
docker cp -q "$R:/koh" "$T/koh"
mkdir -p "$T/apps"
for app in cli stdlib bundled sinatra ffi; do cp -R "$K/examples/$app" "$T/apps/$app"; done
docker rm -f "$C" >/dev/null 2>&1 || true
docker create --platform "$PLATFORM" --name "$C" --user 65534:65534 -e HOME=/tmp -w /tmp alpine:3.22 sh /tool-inner.sh >/dev/null
docker cp -q "$T/koh" "$C:/usr/local/bin/koh"
docker cp -q "$T/apps" "$C:/apps"
docker cp -q "$K/test/tool-inner.sh" "$C:/tool-inner.sh"
docker start -a "$C"
mkdir -p "$OUT"
docker cp -q "$C:/tmp/out/." "$OUT/"
