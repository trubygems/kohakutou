#!/bin/sh
if [ -n "${KOH_ARCH:-}" ] && [ "${KOH_ARCH}" != "$(uname -m)" ] && command -v arch >/dev/null 2>&1; then exec arch -"${KOH_ARCH}" "$0" "$@"; fi
# The macOS prebuilt runtime and the koh binary made from it, as $KOH_WORK/out/runtime and $KOH_WORK/out/koh. An app's
# database replaces the runtime's section of zeros, so packaging one needs no linker: see lib/kohakutou/macho.rb.
#
# Run platform/native-layers.sh ensure first. Optional env: KOH_WORK and KOH_RUBY_SERIES, see env.sh.
set -e
K=$(cd "$(dirname "$0")/../.." && pwd)
. "$K/platform/macos/env.sh"
A=$(mktemp -d)
trap 'rm -rf "$A"' EXIT
mkdir "$A/runtime"
: > "$A/runtime/koh.gems"
KOH_APPS=$A APPS=runtime KOH_RUNTIME_ONLY=1 sh "$K/platform/macos/build.sh"
PATH=$M/ruby/bin:$PATH sh "$K/platform/build-tool.sh" "$M/out/runtime" "$M/out/koh"
ls -la "$M/out/koh"
