#!/bin/sh
# Copies what a build needs into a Ruby image's container, at /koh, and the prebuilt runtime from
# $KOH_IMAGE_RUNTIME if that's set, at /opt/koh-runtime.
# usage: copy-in.sh <container>
set -e
C=${1:?usage: copy-in.sh <container>}
K=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d); R=""
trap 'rm -rf "$T"; [ -z "$R" ] || docker rm -f "$R" >/dev/null 2>&1 || true' EXIT
mkdir -p "$T/koh/platform"
cp -R "$K/exe" "$K/lib" "$K/runtime" "$T/koh/"
cp -R "$K/platform/linux" "$K/platform/hold-gems.sh" "$K/platform/shadow-exts.sh" "$T/koh/platform/"
docker cp -q "$T/koh" "$C:/koh"
if [ -n "${KOH_IMAGE_RUNTIME:-}" ]; then
  # The image has no command to run, and docker create only needs one named.
  R=$(docker create --platform "${PLATFORM:-linux/arm64}" "$KOH_IMAGE_RUNTIME" /koh-runtime)
  docker cp -q "$R:/koh-runtime" - | docker cp -q - "$C:/opt/"
fi
