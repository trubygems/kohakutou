#!/bin/bash
# ruby-packer (YOU54F's fork, 2023): rubyc compiles its own Ruby 3.2.2 with the app inside. The Ruby can't
# be chosen, so the gems here run on 3.2, not 4.0.
TOOL=${TOOL:-rubypacker}; . "$(dirname "$0")/../lib.sh"
CACHE=$CMP/out/cache/rp; mkdir -p "$CACHE"
[ -f "$CACHE/rubyc-Linux-aarch64" ] || { curl -fsSL -o "$CACHE/rubyc.tgz" https://github.com/YOU54F/ruby-packer/releases/download/rel-20230812/rubyc-Linux-aarch64.tar.gz; tar -xzf "$CACHE/rubyc.tgz" -C "$CACHE"; }
INNER='set -e
apt-get update -qq >/dev/null; apt-get install -y -qq squashfs-tools bison libgdbm-dev libreadline-dev >/dev/null 2>&1 || true
cp -r /src /work; cd /work
# The lock names a Bundler that needs Ruby 3.3 or newer, so its 3.2 has to resolve versions for itself.
rm Gemfile.lock
/rp/rubyc-Linux-aarch64 --root=/work --tmpdir=/tmp/rubyc --output=/pkg/$APP --make-args="-j4" bin/$APP'
pkg() { docker run --rm --platform "$PLATFORM" -v "$CMP/apps/$1:/src:ro" -v "$OUT/$1:/pkg" -v "$CACHE:/rp:ro" -e APP="$1" ruby:4.0.9-bookworm bash -c "$INNER"; }
mkdir -p "$OUT/broker" "$OUT/client"
build() { pkg client && pkg broker; }
timed build_s build > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; exit 1; }
measure; bare_image
# Its broker binary stops at puma's extension, as gems' extensions aren't linked in: "undefined symbol:
# Init_puma_http11". So this keeps the broker's size in sizes, and tests the client against truby's broker.
if ! docker run --rm --tmpfs /tmp:exec -e PORT=9292 "koh-cmp-$TOOL" sh -c '/opt/broker/broker & sleep 8; kill -0 $! 2>/dev/null'; then
  printf 'FROM koh-cmp-%s\nCOPY broker /opt/truby-broker\n' "$TOOL" | docker build -q -t "koh-cmp-$TOOL-tr" -f - "$CMP/out/truby" >/dev/null
  "$CMP/check.sh" "$TOOL" docker "koh-cmp-$TOOL-tr" /opt/truby-broker/broker /opt/client/client
fi
