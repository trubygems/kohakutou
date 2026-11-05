#!/bin/bash
# Plain CRuby, as the baseline for speed: no packager, the official image, the locked gems installed
# with Bundler, and each app started with bundle exec. Sizes are the app and its gems, without Ruby.
# With TOOL=cruby-standalone, each app starts on the load paths from bundle install --standalone instead,
# which shows how much of that time is Bundler's.
TOOL=${TOOL:-cruby}; . "$(dirname "$0")/../lib.sh"
BASE=ruby:4.0.9-slim-bookworm
# The official image points BUNDLE_APP_CONFIG somewhere global, so each app sets its own.
INNER='set -e
cd /pkg; cp -R /src/. .
export BUNDLE_APP_CONFIG=/pkg/.bundle
bundle config set --local path vendor >/dev/null
bundle config set --local deployment true >/dev/null
if [ "$MODE" = cruby-standalone ]; then
  bundle install --quiet --standalone
  # representable reads Gem.loaded_specs["multi_json"], which only Bundler fills in, and the standalone
  # setup turns Kernel#gem into a no-op. So the entries are written out from the lockfile.
  printf "require \"/opt/%s/vendor/bundler/setup\"\n" "$APP" > boot.rb
  sed -nE "s/^    ([^ ]+) \(([^-)]+)[^)]*\)$/Gem.loaded_specs[\"\1\"] = Gem::Specification.new(\"\1\", \"\2\")/p" Gemfile.lock >> boot.rb
  printf "#!/bin/sh\nexec ruby -r /opt/%s/boot /opt/%s/bin/%s \"\$@\"\n" "$APP" "$APP" "$APP" > "$APP"
else
  bundle install --quiet
  printf "#!/bin/sh\nexport BUNDLE_GEMFILE=/opt/%s/Gemfile BUNDLE_APP_CONFIG=/opt/%s/.bundle\nexec bundle exec ruby /opt/%s/bin/%s \"\$@\"\n" "$APP" "$APP" "$APP" "$APP" > "$APP"
fi
chmod +x "$APP"'
pkg() { docker run --rm --platform "$PLATFORM" -v "$CMP/apps/$1:/src:ro" -v "$OUT/$1:/pkg" -e APP="$1" -e MODE="$TOOL" ruby:4.0.9-bookworm bash -c "$INNER"; }
rm -rf "$OUT/broker" "$OUT/client"; mkdir -p "$OUT/broker" "$OUT/client"
build() { pkg client && pkg broker; }
timed build_s build > "$OUT/build.log" 2>&1 || { tail -20 "$OUT/build.log"; exit 1; }
measure; bare_image
"$CMP/check.sh" "$TOOL" docker "koh-cmp-$TOOL" /opt/broker/broker /opt/client/client
