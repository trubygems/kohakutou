#!/bin/bash
# Gets the Linux build images, each built on the one below only when no image exists for its inputs:
#
#   deps -> ruby -> runtime       the prebuilt runtime, also what a release ships
#                -> gems-broker   the pact binaries' gems
#                -> gems-test     the examples' and test apps' gems
#
# usage: layers.sh key <layer>             prints the layer's key
#        layers.sh ref <layer>             prints the image the layer would be published as
#        layers.sh ensure <layer>...       prints KOH_IMAGE_<LAYER>=<image> for each, for $GITHUB_ENV
#
# A key hashes everything going into the layer, and the key of the layer below. A published image is
# pulled when there is one. Otherwise it's built under a local name, which only this daemon can see.
#
# Env:
#   PLATFORM            linux/arm64 or linux/amd64, default linux/arm64
#   KOH_RUBY_SERIES     a series from platform/ruby-versions, default 4.0
#   KOH_LAYER_REGISTRY  where images are published, default git.local/you54f/kohakutou-build. GitHub's CI uses
#                       ghcr.io/<owner>/kohakutou-build.
#                       The host needs a dot or port, or Docker takes it for a name on Docker Hub.
#   KOH_LAYER_PUBLISH   1 to build what's missing from clean and push it. Set only on main, where what
#                       goes in has been reviewed, as later runs trust these images.
#   KOH_LAYER_REBUILD   1 to build every layer from clean and ignore the published images, which finds
#                       an input missing from a key, and whatever moved since: gems' dependencies
#                       aren't pinned. Nothing is pushed.
set -euo pipefail
cd "$(dirname "$0")/.."

PLATFORM=${PLATFORM:-linux/arm64}; ARCH=${PLATFORM#linux/}
KOH_RUBY_SERIES=${KOH_RUBY_SERIES:-4.0}
REGISTRY=${KOH_LAYER_REGISTRY:-git.local/you54f/kohakutou-build}
PUBLISH=${KOH_LAYER_PUBLISH:-}; REBUILD=${KOH_LAYER_REBUILD:-}

sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; }

# Each file's path and contents, in an order that doesn't depend on the machine.
files() { find "$@" -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s\n' "$f"; cat "$f"; done; }

below() {
  case "$1" in
    deps) ;;
    ruby) echo deps ;;
    runtime|gems-broker|gems-test) echo ruby ;;
    *) echo "unknown layer: $1" >&2; return 1 ;;
  esac
}

inputs() {
  case "$1" in
    deps) files docker/Dockerfile.deps ;;
    ruby) files docker/Dockerfile.ruby; grep "^$KOH_RUBY_SERIES " platform/ruby-versions ;;
    runtime) files docker/Dockerfile.runtime exe lib runtime platform/linux/build.sh platform/build-tool.sh platform/hold-gems.sh ;;
    gems-broker) files docker/Dockerfile.gems platform/linux/install-gems.sh platform/hold-gems.sh ;;
    gems-test)
      files docker/Dockerfile.gems test/prepare-app.sh platform/hold-gems.sh
      # shellcheck disable=SC2046
      files $(find examples test/apps -type f \( -name koh.gems -o -name koh.install -o -name koh.setup \))
      ;;
  esac
}

key() {
  local under; under=$(below "$1")
  { [ -z "$under" ] || key "$under"; inputs "$1"; } | sha | cut -c1-16
}

tag() {
  case "$1" in
    deps) echo "deps-$ARCH-$(key "$1")" ;;
    *) echo "$1-$KOH_RUBY_SERIES-$ARCH-$(key "$1")" ;;
  esac
}

# Sets REF_<layer> to an image, so each layer is looked at once however many layers sit on it.
ensure() {
  local layer=$1 var="REF_${1//-/_}" t published local_ref under base=
  [ -z "${!var:-}" ] || return 0
  t=$(tag "$layer"); published=$REGISTRY:$t; local_ref=kohakutou-build:$t

  if [ -z "$REBUILD" ]; then
    if docker pull -q --platform "$PLATFORM" "$published" >/dev/null 2>&1; then
      echo "$layer: published $published" >&2; printf -v "$var" '%s' "$published"; return 0
    fi
    # Publishing never trusts a local image, as any branch's run on this daemon could have built it.
    if [ -z "$PUBLISH" ] && docker image inspect "$local_ref" >/dev/null 2>&1; then
      echo "$layer: local $local_ref" >&2; printf -v "$var" '%s' "$local_ref"; return 0
    fi
  fi

  under=$(below "$layer")
  if [ -n "$under" ]; then ensure "$under"; local base_var="REF_${under//-/_}"; base=${!base_var}; fi

  local args=(--platform "$PLATFORM" --build-arg "KOH_RUBY_SERIES=$KOH_RUBY_SERIES" --build-arg "BASE=$base")
  [ -z "$PUBLISH$REBUILD" ] || args+=(--no-cache)
  # Links a new package to this repository, as GHCR needs to give the repository's workflows access to it.
  [ -z "$PUBLISH" ] || args+=(--label "org.opencontainers.image.source=${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-you54f/kohakutou}")
  case "$layer" in
    gems-broker) args+=(-f docker/Dockerfile.gems --target broker) ;;
    gems-test) args+=(-f docker/Dockerfile.gems --target test) ;;
    *) args+=(-f "docker/Dockerfile.$layer") ;;
  esac
  echo "$layer: building $local_ref" >&2
  docker build "${args[@]}" -t "$local_ref" . >&2
  printf -v "$var" '%s' "$local_ref"

  if [ -n "$PUBLISH" ]; then
    docker tag "$local_ref" "$published"
    docker push -q "$published" >&2
    echo "$layer: pushed $published" >&2
    printf -v "$var" '%s' "$published"
  fi
}

cmd=${1:-}; shift || true
case "$cmd" in
  key) key "${1:?usage: layers.sh key <layer>}" ;;
  ref) echo "$REGISTRY:$(tag "${1:?usage: layers.sh ref <layer>}")" ;;
  ensure)
    [ $# -gt 0 ] || { echo "usage: layers.sh ensure <layer>..." >&2; exit 2; }
    for layer in "$@"; do ensure "$layer"; done
    for layer in "$@"; do
      var="REF_${layer//-/_}"; name=$(printf '%s' "${layer//-/_}" | tr '[:lower:]' '[:upper:]')
      echo "KOH_IMAGE_$name=${!var}"
    done
    ;;
  *) sed -n '2,10p' "$0" >&2; exit 2 ;;
esac
