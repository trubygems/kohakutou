#!/bin/bash
# The Windows prebuilt runtime and the koh binary made from it, as $KOH_WORK/out/runtime.exe and out/koh.exe. An app's
# database goes in as a new section, so packaging one needs no linker: see lib/kohakutou/pe.rb.
#
# Run platform/native-layers.sh ensure first, in an MSYS2 CLANGARM64 shell. Optional env: KOH_WORK, KOH_RUBY_SERIES and KOH_ARCH
# (arm64 or x64, see env.sh).
set -e
K=$(cd "$(dirname "$0")/../.." && pwd)
M=$(cygpath -u "${KOH_WORK:-$HOME/koh}")
A=$(mktemp -d)
trap 'rm -rf "$A"' EXIT
mkdir "$A/runtime"
: > "$A/runtime/koh.gems"
KOH_APPS=$A APPS=runtime KOH_RUNTIME_ONLY=1 bash "$K/platform/windows/build.sh"
PATH=$M/ruby/bin:$PATH sh "$K/platform/build-tool.sh" "$M/out/runtime.exe" "$M/out/koh.exe"
ls -la "$M/out/koh.exe"
