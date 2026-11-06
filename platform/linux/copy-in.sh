#!/bin/sh
# Copies what a build needs into a Ruby image's container, at /koh.
# usage: copy-in.sh <container>
set -e
K=$(cd "$(dirname "$0")/../.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/koh/platform"
cp -R "$K/bin" "$K/lib" "$K/runtime" "$T/koh/"
cp -R "$K/platform/linux" "$K/platform/hold-gems.sh" "$T/koh/platform/"
docker cp -q "$T/koh" "${1:?usage: copy-in.sh <container>}:/koh"
