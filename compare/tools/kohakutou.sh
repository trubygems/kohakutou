#!/bin/bash
# Kohakutou: every native extension compiled and linked statically for each app. Needs the Ruby image
# from docker/Dockerfile.ruby, which takes far longer than the link and isn't counted in build_s.
TOOL=${TOOL:-kohakutou}; . "$(dirname "$0")/../lib.sh"
RUBY_IMAGE=${RUBY_IMAGE:-kohakutou-ruby:4.0-arm64}
docker image inspect "$RUBY_IMAGE" >/dev/null 2>&1 || docker build --platform "$PLATFORM" -f "$K/docker/Dockerfile.ruby" -t "$RUBY_IMAGE" "$K/platform" || exit 1
build() {
  docker rm -f koh-cmp-build >/dev/null 2>&1
  docker create --platform "$PLATFORM" --name koh-cmp-build "$RUBY_IMAGE" sh /koh/platform/linux/prepare.sh >/dev/null &&
  sh "$K/platform/linux/copy-in.sh" koh-cmp-build &&
  docker cp -q "$K/examples/pact_broker" koh-cmp-build:/apps &&
  docker start -a koh-cmp-build
}
timed build_s build > "$OUT/build.log" 2>&1 || { tail -20 "$OUT/build.log"; exit 1; }
rm -rf "$OUT/broker" "$OUT/client"; mkdir -p "$OUT/broker" "$OUT/client"
docker cp -q koh-cmp-build:/out/broker "$OUT/broker/broker"; docker cp -q koh-cmp-build:/out/client "$OUT/client/client"
docker rm -f koh-cmp-build >/dev/null
measure; bare_image
"$CMP/check.sh" kohakutou docker koh-cmp-kohakutou /opt/broker/broker /opt/client/client
