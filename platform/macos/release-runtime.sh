#!/bin/bash
# Puts the runtime layer's two files in <dir> for each Ruby series, named as platform/linux/release-runtime.sh names
# Linux's, with their manifest entries in <dir>/macos.entries for its collect to merge.
#
# usage: release-runtime.sh <dir> <work>    <work>-<series> is each series' KOH_WORK, which is part of a layer's key
#
# Only a runtime published from main can be released, so this fails rather than building one.
set -euo pipefail
cd "$(dirname "$0")/../.."
[ $# = 2 ] || { echo "usage: $0 <dir> <work>" >&2; exit 1; }
dir=$1; work=$2

arch=${ARCH:-$(uname -m)}
[ "$arch" != x86_64 ] || arch=amd64
sum() { shasum -a 256 "$1" | cut -d' ' -f1; }

mkdir -p "$dir"
: > "$dir/macos-$arch.entries"
while read -r series version; do
  export KOH_RUBY_SERIES=$series KOH_WORK=$work-$series
  bash platform/native-layers.sh fetch runtime
  key=$(cat "$KOH_WORK/.layer-runtime")
  file=koh-runtime-$version-macos-$arch
  tool=koh-$version-macos-$arch
  cp "$KOH_WORK/out/runtime" "$dir/$file"
  cp "$KOH_WORK/out/koh" "$dir/$tool"
  # What people download has to be signed, or arm64 macOS kills it.
  codesign -v --strict "$dir/$file"
  codesign -v --strict "$dir/$tool"
  echo "$file: $(du -h "$dir/$file" | cut -f1), key $key"
  echo "    {\"file\": \"$file\", \"ruby\": \"$version\", \"series\": \"$series\", \"os\": \"macos\", \"arch\": \"$arch\", \"key\": \"$key\", \"sha256\": \"$(sum "$dir/$file")\", \"tool\": \"$tool\", \"tool_sha256\": \"$(sum "$dir/$tool")\"}" >> "$dir/macos-$arch.entries"
done < <(awk '!/^#/ && NF { print $1, $2 }' platform/ruby-versions)
