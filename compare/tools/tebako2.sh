#!/bin/bash
# Tebako v2, the Rust rewrite: fetches a runtime, gathers the app into a filesystem image, and appends
# it. Self-contained mode, as the shared-runtime mode downloads the runtime on first run. Native gems
# compile against the build machine, so psych and puma want its libyaml and libssl on the target too.
TARGET_LIBS=${TARGET_LIBS:-libssl3 libyaml-0-2}; TOOL=${TOOL:-tebako2}; . "$(dirname "$0")/../lib.sh"
V=2.8.68; SUM=238a470f008cfd0c12317a0ebf593d21c0185fff366366df18e1cefe20996a34
CACHE=$CMP/out/cache; mkdir -p "$CACHE"
[ -f "$CACHE/tebako" ] || curl -fsSL -o "$CACHE/tebako" "https://github.com/tamatebako/tebako/releases/download/v$V/tebako-$V-linux-gnu-arm64"
[ "$(shasum -a 256 "$CACHE/tebako" | cut -d' ' -f1)" = "$SUM" ] || { echo "tebako checksum differs"; exit 1; }
chmod +x "$CACHE/tebako"
INNER='set -e
cp -r /src /work; cd /work
tebako press -r /work -e bin/$APP -R ${RUBY_V} -m self-contained --no-sign -o /pkg/$APP'
pkg() { docker run --rm --platform "$PLATFORM" -v "$CMP/apps/$1:/src:ro" -v "$OUT/$1:/pkg" -v "$CACHE/tebako:/usr/local/bin/tebako:ro" \
  -e APP="$1" -e RUBY_V="${RUBY_V:-4.0.5}" ${TEBAKO_ENV:-} ruby:4.0.9-bookworm bash -c "$INNER"; }
rm -rf "$OUT/broker" "$OUT/client"; mkdir -p "$OUT/broker" "$OUT/client"
build() { pkg broker && pkg client; }
timed build_s build > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; exit 1; }
measure; bare_image
"$CMP/check.sh" tebako2 docker koh-cmp-tebako2 /opt/broker/broker /opt/client/client
