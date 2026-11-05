#!/bin/bash
# Ocran: a self-extracting executable made from the installed Ruby and gems, unpacked on each launch.
# The broker never exits, so as Ocran's README suggests, it stops once loaded when Ocran runs it to find
# dependencies. Without that run Ocran misses shared libraries like libssl.
TOOL=${TOOL:-ocran}; . "$(dirname "$0")/../lib.sh"
INNER='set -e
gem install --no-document ocran >/dev/null
cp -r /src /work; cd /work
bundle config set --local without "development test"
bundle install --quiet
if [ $APP = broker ]; then sed -i "/puma\/cli/a if defined?(Ocran); require %q(bundler/setup); require %q(sequel); require %q(sqlite3); require %q(pact_broker); exit; end" bin/broker; fi
if [ $APP = client ]; then sed -i "/pact_broker\/client\/cli\/broker/i if defined?(Ocran); require %q(bundler/setup); require %q(openssl); require %q(net/http); require %q(yaml); require %q(pact_broker/client); end" bin/client; fi
export BUNDLE_GEMFILE=$PWD/Gemfile
ocran bin/$APP $EXTRA --gemfile Gemfile --gem-full --add-all-core --console --output /pkg/$APP'
pkg() { docker run --rm --platform "$PLATFORM" -v "$CMP/apps/$1:/src:ro" -v "$OUT/$1:/pkg" -e APP="$1" -e EXTRA="$2" ruby:4.0.9-bookworm bash -c "$INNER"; }
rm -rf "$OUT/broker" "$OUT/client"; mkdir -p "$OUT/broker" "$OUT/client"
build() { pkg broker config.ru && pkg client ''; }
timed build_s build > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; exit 1; }
measure; bare_image
"$CMP/check.sh" ocran docker koh-cmp-ocran /opt/broker/broker /opt/client/client
