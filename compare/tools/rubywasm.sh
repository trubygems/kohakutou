#!/bin/bash
# ruby.wasm: the prebuilt WASI Ruby with the client's gems packed in, run under wasmtime. This is a probe and
# not a run of check.sh, as there's no socket extension in the build, so nothing can reach the broker. The
# broker can't be tried for the same reason, and its native gems would need building for WASI as well.
# `rbwasm build` has no WASI SDK for arm64 Linux, so gems with extensions, like bigdecimal, aren't available.
TOOL=${TOOL:-rubywasm}; . "$(dirname "$0")/../lib.sh"
RV=2.10.1
INNER="$(cat <<'SH'
set -e
apt-get update -qq >/dev/null; apt-get install -y -qq xz-utils >/dev/null 2>&1
gem install --no-document ruby_wasm -v "$RV" >/dev/null 2>&1
cd /tmp
curl -fsSL "https://github.com/ruby/ruby.wasm/releases/download/$RV/ruby-4.0-wasm32-unknown-wasip1-full.tar.gz" | tar xz
d=$PWD/ruby-4.0-wasm32-unknown-wasip1-full
WT=$(gem list -r '^wasmtime$' 2>/dev/null | sed -E 's/.*\(([0-9.]+).*/\1/')
curl -fsSL "https://github.com/bytecodealliance/wasmtime/releases/download/v$WT/wasmtime-v$WT-aarch64-linux.tar.xz" | tar xJ
cp wasmtime-*/wasmtime /pkg/wasmtime
cp -r /src /work; cd /work
bundle config set --local path vendor >/dev/null; bundle install --quiet
rm -rf vendor/ruby/*/cache vendor/ruby/*/gems/*/ext; find vendor -name '*.so' -delete
mkdir -p /stage/usr; cp -R /work /stage/app; cp -R "$d/usr/local" /stage/usr/local
rm -rf /stage/usr/local/include /stage/usr/local/share
rbwasm pack "$d/usr/local/bin/ruby" --dir /stage/usr::/usr --dir /stage/app::/app -o /pkg/client.wasm >/dev/null
SH
)"
rm -f "$OUT/client.wasm" "$OUT/wasmtime"
docker run --rm --platform "$PLATFORM" -v "$CMP/apps/client:/src:ro" -v "$OUT:/pkg" -e RV="$RV" ruby:4.0.9-bookworm bash -c "$INNER" || exit 1
RUN="$(cat <<'SH'
W="/o/wasmtime run /o/client.wasm"
P='$LOAD_PATH.unshift(*Dir["/app/vendor/ruby/4.0.0/gems/*/lib"]);'
t() { printf -- '--- %s\n' "$1"; s=$(date +%s%N); $W -e "$P $2" -- "${@:3}" 2>&1 | head -2 | cut -c1-180; echo "$(( ($(date +%s%N)-s)/1000000 )) ms"; }
t "first run, which compiles the module" 'puts RUBY_DESCRIPTION'
t "socket" 'require "socket"'
t "net/http" 'require "net/http"'
t "bigdecimal" 'require "bigdecimal"'
t "client version" 'require "pact_broker/client/cli/broker"; PactBroker::Client::CLI::Broker.start' version
t "client version, again" 'require "pact_broker/client/cli/broker"; PactBroker::Client::CLI::Broker.start' version
t "client over HTTP" 'require "pact_broker/client/cli/broker"; PactBroker::Client::CLI::Broker.start' list-latest-pact-versions -b http://127.0.0.1:1
SH
)"
docker run --rm --platform "$PLATFORM" -v "$OUT:/o:ro" "$BASE" bash -c "$RUN" | tee "$RESULTS/rubywasm.txt"
printf 'client.wasm %s KiB, %s bytes gzipped; wasmtime %s KiB, %s bytes gzipped\n' \
  "$(du -k "$OUT/client.wasm" | cut -f1)" "$(gzip -c "$OUT/client.wasm" | wc -c | tr -d ' ')" \
  "$(du -k "$OUT/wasmtime" | cut -f1)" "$(gzip -c "$OUT/wasmtime" | wc -c | tr -d ' ')" | tee -a "$RESULTS/rubywasm.txt"
