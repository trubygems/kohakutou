#!/bin/bash
# traveling-ruby's truby: a prebuilt Ruby and prebuilt native gems, with nothing compiled. It only has
# extensions for the versions it built, so the locked nokogiri and prism have to move to those.
TOOL=${TOOL:-truby}; . "$(dirname "$0")/../lib.sh"
TARGET=${TARGET:-linux-arm64}
INNER='set -e
gem install --no-document traveling-ruby >/dev/null
cp -r /src /work; cd /work
sed -i /nokogiri/d Gemfile; printf "%b" "$PINS" >> Gemfile
rm Gemfile.lock; bundle lock --add-platform ruby >/dev/null
truby check --name "$APP" --targets "$TARGET" --ruby 4.0.9 > /tmp/check 2>&1 || { cat /tmp/check; exit 1; }
truby package --name "$APP" --app-version 1.0.0 --targets "$TARGET" --ruby 4.0.9 --out /pkg $KEEP'
pkg() { # app pins keep-options
  docker run --rm --platform "$PLATFORM" -v "$CMP/apps/$1:/src:ro" -v "$OUT/$1-pkg:/pkg" -e APP="$1" -e TARGET="$TARGET" \
    -e PINS="$2" -e KEEP="$3" ruby:4.0.9-bookworm bash -c "$INNER"
}
rm -rf "$OUT/broker" "$OUT/client" "$OUT/broker-pkg" "$OUT/client-pkg"; mkdir -p "$OUT/broker-pkg" "$OUT/client-pkg" "$OUT/broker" "$OUT/client"
build() {
  pkg broker 'gem "nokogiri", "1.19.5"\ngem "prism", "1.9.0"\n' '--keep pact_broker/public' &&
  pkg client 'gem "prism", "1.9.0"\n' ''
}
timed build_s build > "$OUT/build.log" 2>&1 || { tail -30 "$OUT/build.log"; exit 1; }
for a in broker client; do tar -xzf "$OUT/$a-pkg/$a-1.0.0-$TARGET.tar.gz" -C "$OUT/$a" --strip-components=1; done
rm -rf "$OUT/broker-pkg" "$OUT/client-pkg"
measure; bare_image
"$CMP/check.sh" "$TOOL" docker "koh-cmp-$TOOL" /opt/broker/broker /opt/client/client
