#!/bin/bash
# rubytranspiler: pact_broker and pact_broker-client ported to mruby, each linked into one executable with
# its Ruby files compiled to bytecode. It packages these two apps only, not any Gemfile, so this takes its
# release rather than building apps/. Its broker is pact_broker 2.121.2 and its client 1.78.0. pact-broker-ui
# is the broker here, as the checks include the UI. It listens on loopback unless BROKER_BIND says otherwise.
# Needs gt, signed in to the Gitea instance. RT_VERSION picks a release, the latest by default.
TOOL=${TOOL:-rubytranspiler}; . "$(dirname "$0")/../lib.sh"
TARGET=${TARGET:-linux-arm64}
DL=$OUT/dl; rm -rf "$DL" "$OUT/broker" "$OUT/client"; mkdir -p "$DL" "$OUT/broker" "$OUT/client"
V=${RT_VERSION:-$(gt release view -R you54f/rubytranspiler --json tag --jq .tag)}
gt release download "$V" -R you54f/rubytranspiler -p "pact-$V-$TARGET.tar.gz" -p SHA256SUMS -D "$DL" || exit 1
( cd "$DL" && shasum -a 256 -c SHA256SUMS --ignore-missing ) || exit 1
tar -xzf "$DL/pact-$V-$TARGET.tar.gz" -C "$DL"
cp "$DL/pact-$V-$TARGET/pact-broker-ui" "$OUT/broker/broker"; cp "$DL/pact-$V-$TARGET/pact-broker-client" "$OUT/client/client"
echo "$V" > "$OUT/version"; rm -rf "$DL"
measure; bare_image
DOCKER_ARGS="-e BROKER_BIND=0.0.0.0" "$CMP/check.sh" "$TOOL" docker "koh-cmp-$TOOL" /opt/broker/broker /opt/client/client
