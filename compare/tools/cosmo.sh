#!/bin/bash
# Ocran with CosmoRuby: one file for every OS and CPU, with no dlopen, so only the extensions built into
# ruby.com work. That rules out the broker (nokogiri, puma), so this packs the client and tests it against
# truby's broker. Ocran refuses rbs, a native gem the client never loads, so rdoc is held below 8, which doesn't need it. Run tools/truby.sh first. Ruby 4.0.6, the newest CosmoRuby.
TOOL=${TOOL:-cosmo}; . "$(dirname "$0")/../lib.sh"
CACHE=$CMP/out/cache/cosmo; SUM=79854240cdebb96ae4de47790e47772fb82c15b74929e26282e78a31a2540926; mkdir -p "$CACHE"
[ -f "$CACHE/ruby.com" ] || curl -fsSL -o "$CACHE/ruby.com" https://github.com/Largo/cosmoruby/releases/download/v4.0.6-cosmo6/ruby.com
[ "$(shasum -a 256 "$CACHE/ruby.com" | cut -d' ' -f1)" = "$SUM" ] || { echo "ruby.com checksum differs"; exit 1; }
INNER='set -e
gem install --no-document ocran >/dev/null
cp -r /src /work; cd /work
echo "gem %q(rdoc), %q(< 8)" >> Gemfile; rm Gemfile.lock
bundle config set --local without "development test"
bundle install --quiet
export BUNDLE_GEMFILE=$PWD/Gemfile
cp /c/ruby.com /tmp/ruby.com; chmod +x /tmp/ruby.com
sed -i "/pact_broker\/client\/cli\/broker/i if defined?(Ocran); require %q(bundler/setup); require %q(pact_broker/client); end" bin/client
ocran bin/client --gem-full --cosmo-ruby /tmp/ruby.com --output /pkg/client'
mkdir -p "$OUT/client" "$OUT/broker"
build() { docker run --rm --platform "$PLATFORM" -v "$CMP/apps/client:/src:ro" -v "$OUT/client:/pkg" -v "$CACHE:/c:ro" ruby:4.0.9-bookworm bash -c "$INNER"; }
timed build_s build > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; exit 1; }
cp -R "$CMP/out/truby/broker/." "$OUT/broker/"
measure; bare_image
# An APE file needs a shell to start it where the kernel has no binfmt rule, so exec alone fails.
"$CMP/check.sh" cosmo docker koh-cmp-cosmo /opt/broker/broker "sh /opt/client/client"
