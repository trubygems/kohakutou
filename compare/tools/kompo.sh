#!/bin/bash
# Kompo: compiles Ruby and links gems' extensions statically, with files embedded through a Rust VFS.
# Linux only here, as on macOS it needs a Homebrew tap. Rust comes from rustup, inside the container.
# Built from its repo: the 0.4.0 gem lacks taski in its gemspec and doesn't match the newest kompo-vfs,
# failing the link on COMPRESSION_ENABLED. As in its samples, nokogiri and sqlite3 build from source.
# The broker builds but can't start: Ruby's own json 2.18 extension is what loads, under json 3.1's Ruby
# files (undefined method default_sort_keys_proc=). pact_broker requires json >= 2.19.9, so it can't be
# pinned down to match. So this keeps the broker's size in sizes, and tests the client against truby's.
TOOL=${TOOL:-kompo}; . "$(dirname "$0")/../lib.sh"
INNER="$(cat <<'SH'
set -e
apt-get update -qq >/dev/null; apt-get install -y -qq libyaml-dev libffi-dev libgmp-dev zlib1g-dev libssl-dev bison >/dev/null
[ -x ~/.cargo/bin/cargo ] || curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal >/dev/null 2>&1
export PATH=$HOME/.cargo/bin:$PATH
# Rust from late 2026 rejects how kompo-vfs defines read and close.
rustup toolchain install 1.90.0 --profile minimal >/dev/null 2>&1; rustup default 1.90.0 >/dev/null 2>&1
[ -d /root/kompo-src ] || git clone -q --depth 1 https://github.com/ahogappa/kompo /root/kompo-src
( cd /root/kompo-src && gem build -q kompo.gemspec -o /tmp/kompo.gem >/dev/null 2>&1 && gem install --no-document /tmp/kompo.gem >/dev/null )
gem install --no-document taski -v '~> 0.10.0' >/dev/null
cp -r /src /work; cd /work
sed -i -E "s/gem '(nokogiri|sqlite3)', '([0-9.]+)'/gem '\\1', '\\2', force_ruby_platform: true/" Gemfile; rm Gemfile.lock
kompo --version
kompo -e bin/$APP -o /pkg --ruby-version=4.0.9 $EXTRA
ls -la /pkg
SH
)"
pkg() { docker run --rm --platform "$PLATFORM" -v "$CMP/apps/$1:/src:ro" -v "$OUT/$1:/pkg" -v koh-cmp-kompo-head:/root \
  -e APP="$1" -e EXTRA="$2" ruby:4.0.9-bookworm bash -c "$INNER"; }
rm -f "$OUT/broker/"* "$OUT/client/"*; mkdir -p "$OUT/broker" "$OUT/client"
build() { pkg client ""; pkg broker config.ru; }
timed build_s build > "$OUT/build.log" 2>&1
f=$(find "$OUT/client" -maxdepth 1 -type f | head -1); [ -n "$f" ] || { tail -30 "$OUT/build.log"; exit 1; }
[ "$f" = "$OUT/client/client" ] || mv "$f" "$OUT/client/client"
f=$(find "$OUT/broker" -maxdepth 1 -type f | head -1); [ -n "$f" ] || { tail -30 "$OUT/build.log"; exit 1; }
[ "$f" = "$OUT/broker/broker" ] || mv "$f" "$OUT/broker/broker"
measure; bare_image
printf 'FROM koh-cmp-%s\nCOPY broker /opt/truby-broker\n' "$TOOL" | docker build -q -t "koh-cmp-$TOOL-tr" -f - "$CMP/out/truby" >/dev/null
"$CMP/check.sh" "$TOOL" docker "koh-cmp-$TOOL-tr" /opt/truby-broker/broker /opt/client/client
