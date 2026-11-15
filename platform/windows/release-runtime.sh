#!/bin/bash
# Puts the runtime layer's two files in <dir> for each Ruby series, named as platform/linux/release-runtime.sh names
# Linux's, with their manifest entries in <dir>/windows-<arch>.entries for its collect to merge.
#
# usage: release-runtime.sh <dir> <work>    <work>-<series> is each series' KOH_WORK, which is part of a layer's key
#
# Only a runtime published from main can be released, so this fails rather than building one. Run in an MSYS2
# CLANGARM64 shell (CLANG64 with KOH_ARCH=x64) with the packages of kohakutou.yml's Windows job, as those are part of the key too.
set -euo pipefail
cd "$(dirname "$0")/../.."
[ $# = 2 ] || { echo "usage: $0 <dir> <work>" >&2; exit 1; }
dir=$1; work=$2
arch=${KOH_ARCH:-arm64}
sum() { sha256sum "$1" | cut -d' ' -f1; }

mkdir -p "$dir"
: > "$dir/windows-$arch.entries"
while read -r series version; do
  export KOH_RUBY_SERIES=$series KOH_WORK=$work-$series
  bash platform/native-layers.sh fetch runtime
  M=$(cygpath -u "$KOH_WORK")
  key=$(cat "$M/.layer-runtime")
  file=koh-runtime-$version-windows-$arch.exe
  tool=koh-$version-windows-$arch.exe
  cp "$M/out/runtime.exe" "$dir/$file"
  cp "$M/out/koh.exe" "$dir/$tool"
  echo "$file: $(du -h "$dir/$file" | cut -f1), key $key"
  echo "    {\"file\": \"$file\", \"ruby\": \"$version\", \"series\": \"$series\", \"os\": \"windows\", \"arch\": \"$arch\", \"key\": \"$key\", \"sha256\": \"$(sum "$dir/$file")\", \"tool\": \"$tool\", \"tool_sha256\": \"$(sum "$dir/$tool")\"}" >> "$dir/windows-$arch.entries"
done < <(awk '!/^#/ && NF { print $1, $2 }' platform/ruby-versions)
