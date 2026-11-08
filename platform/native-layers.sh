#!/bin/bash
if [ -n "${KOH_ARCH:-}" ] && [ "${KOH_ARCH}" != "$(uname -m)" ] && command -v arch >/dev/null 2>&1; then exec arch -"${KOH_ARCH}" "$0" "$@"; fi
# Gets the macOS and Windows build trees into $KOH_WORK, each built on the one below only when no tarball exists for its
# inputs. These can't run in a container, so where docker/layers.sh has images this has tarballs:
#
#   macOS:    deps -> ruby -> gems -> runtime
#   Windows:          ruby -> gems -> runtime      MSYS2 provides what deps builds, and its packages are in the key instead
#
# usage: native-layers.sh key <layer>       prints the layer's key
#        native-layers.sh ensure [layer]    gets that layer and those below it, default gems
#        native-layers.sh fetch <layer>     gets only that layer, and fails if it isn't published
#
# Run on macOS, or in an MSYS2 CLANGARM64 shell. A key hashes everything going into the layer and the key of the layer
# below. It includes $KOH_WORK, because Ruby's prefix and the gems' Makefiles hold that path, so CI uses a fixed one.
# Reading needs no credentials, and if the registry can't be reached the layer is built here.
#
# runtime is $KOH_WORK/out/runtime and out/koh, as platform/macos/build-runtime.sh makes them, with .exe on Windows.
# The tests' gems stay out: they take a minute, and would need their
# own key.
#
# Env:
#   KOH_RUBY_SERIES     a series from ruby-versions, default 4.0
#   KOH_WORK            as the build scripts take it
#   KOH_MACOS_MIN       as env.sh takes it, and part of the key
#   KOH_LAYER_SERVER    the Gitea to use, default $GITHUB_SERVER_URL, else https://git.local
#   KOH_LAYER_PUBLISH   1 to build what's missing from clean and upload it, with KOH_LAYER_USER and KOH_LAYER_TOKEN. Set
#                       only on main, where what goes in has been reviewed, as later runs trust these tarballs.
#   KOH_LAYER_REBUILD   1 to build every layer from clean and ignore what's published, which finds an input missing from
#                       a key, and whatever moved since: gems' dependencies aren't pinned. Nothing is uploaded.
set -euo pipefail
E=""  # what a binary ends in: .exe on Windows
cd "$(dirname "$0")/.."

PUBLISH=${KOH_LAYER_PUBLISH:-}; REBUILD=${KOH_LAYER_REBUILD:-}
SERVER=${KOH_LAYER_SERVER:-${GITHUB_SERVER_URL:-https://git.local}}
OWNER=${GITHUB_REPOSITORY_OWNER:-you54f}

die() { echo "$*" >&2; exit 1; }

if [ -n "${MSYSTEM:-}" ]; then
  OS=windows; PLATFORM=windows-arm64; LAYERS="ruby gems runtime"; E=.exe
  export KOH_RUBY_SERIES=${KOH_RUBY_SERIES:-4.0}
  V=$(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $2 }' platform/ruby-versions)
  [ -n "$V" ] || die "KOH_RUBY_SERIES=$KOH_RUBY_SERIES isn't in platform/ruby-versions"
  M=$(cygpath -u "${KOH_WORK:-$HOME/koh}")
  # A runner may point these at a file only its own shell can see.
  unset SSL_CERT_FILE CURL_CA_BUNDLE
else
  OS=macos; PLATFORM=macos-${KOH_ARCH:-$(uname -m)}; LAYERS="deps ruby gems runtime"
  K=$(pwd); . platform/macos/env.sh
fi
S=$KOH_RUBY_SERIES; D=platform/$OS; TMP=$M/.layer-tmp

sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi; }

# Each file's path and contents, in an order that doesn't depend on the machine.
files() { find "$@" -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s\n' "$f"; cat "$f"; done; }

below() {
  local under=""
  for l in $LAYERS; do
    if [ "$l" = "$1" ]; then echo "$under"; return; fi
    under=$l
  done
  die "unknown layer on $OS: $1"
}

inputs() {
  case "$OS-$1" in
    macos-deps)
      uname -m; echo "$MACOSX_DEPLOYMENT_TARGET"; clang --version; xcrun --show-sdk-version; echo "$M"
      files platform/macos/env.sh platform/macos/build-deps.sh platform/macos/dep-versions ;;
    macos-ruby)
      grep "^$S " platform/ruby-versions; files platform/macos/build-ruby.sh ;;
    windows-ruby)
      # Locally the layer key captures whatever MSYS2 has installed: pacman's installed package list (base
      # runtime plus the Clang/MinGW packages) plus the prefix and work path. That records state but does not
      # pin or checksum it; CI installs these from a rolling repository (see the workflow install lists) until
      # the MSYS2 packages are replaced by a checksummed toolchain (SPIKE.md: pin the Windows toolchain).
      pacman -Q | grep -E '^(msys2-|mingw-w64-clang-aarch64-)'; echo "MINGW_PREFIX=$MINGW_PREFIX"; echo "$M"
      grep "^$S " platform/ruby-versions; files platform/windows/build-ruby.sh ;;
    *-gems)
      files $D/install-gems.sh platform/hold-gems.sh ;;
    macos-runtime)
      files exe lib runtime platform/macos/build.sh platform/macos/build-runtime.sh platform/build-tool.sh ;;
    windows-runtime)
      files exe lib runtime platform/windows/build.sh platform/windows/build-runtime.sh platform/windows/stub.c platform/windows/vfs.c platform/build-tool.sh ;;
  esac
}

key() {
  local under; under=$(below "$1")
  { [ -z "$under" ] || key "$under"; inputs "$1"; } | sha | cut -c1-16
}

url() { echo "$SERVER/api/packages/$OWNER/generic/kohakutou-layers/$1-$S-$PLATFORM-$2/$1.tar.gz"; }

clear_layer() {
  rm -f "$M/.layer-$1"
  case "$1" in
    deps) rm -rf "$M/deps" "$M/deps-src" ;;
    ruby) rm -rf "$M/ruby" "$M/ruby-$V" ;;
    gems) rm -rf "$M/gems" "$M/static-libs" ;;
    runtime) rm -f "$M/out/runtime$E" "$M/out/koh$E" ;;
  esac
}

build_layer() {
  echo "$1: building"
  clear_layer "$1"
  case "$OS-$1" in
    macos-deps) sh platform/macos/build-deps.sh ;;
    macos-ruby) sh platform/macos/build-ruby.sh ;;
    windows-ruby) bash platform/windows/build-ruby.sh ;;
    macos-gems) sh platform/macos/install-gems.sh ;;
    windows-gems) bash platform/windows/install-gems.sh ;;
    macos-runtime) sh platform/macos/build-runtime.sh ;;
    windows-runtime) bash platform/windows/build-runtime.sh ;;
  esac
}

# Relative names, as a tar given C:/ takes it for a remote host. mtimes stay, so make sees the headers as old as they were.
# Of Ruby's tree, the links need the libraries, headers and enc/encinit.o, and Windows runs bin/gem from it.
pack_layer() {
  case "$1" in
    deps) tar -czf "$2" -C "$M" deps ;;
    ruby) tar -czf "$2" -C "$M" --exclude "ruby-$V/test" --exclude "ruby-$V/spec" --exclude "ruby-$V/benchmark" \
            --exclude "ruby-$V/doc" --exclude "ruby-$V/sample" --exclude '*.log' ruby "ruby-$V" ;;
    gems) tar -czf "$2" -C "$M" gems static-libs ;;
    runtime) tar -czf "$2" -C "$M" "out/runtime$E" "out/koh$E" ;;
  esac
}

# Prints the checksum of what's published, or nothing.
published() {
  local code
  code=$(curl -sL --connect-timeout 10 -o "$TMP/sum" -w '%{http_code}' "$(url "$1" "$2").sha256" || true)
  case "$code" in
    200) cat "$TMP/sum" ;;
    404) ;;
    *) echo "warning: $SERVER answered $code for $1, so treating it as not published" >&2 ;;
  esac
}

fetch_layer() {  # layer key checksum
  echo "$1: fetching $2"
  local tarball=$TMP/$1.tar.gz
  curl -fsSL --retry 2 --connect-timeout 10 -o "$tarball" "$(url "$1" "$2")" || die "$1: published, but the download failed"
  [ "$(sha < "$tarball" | cut -d' ' -f1)" = "$3" ] || die "$1: the download doesn't match its checksum"
  clear_layer "$1"
  tar -xzf "$tarball" -C "$M"
  rm -f "$tarball"
}

put() {  # file url, prints the status. Credentials go on stdin, as arguments can be read from the process list.
  printf 'user = "%s:%s"\n' "$KOH_LAYER_USER" "$KOH_LAYER_TOKEN" |
    curl -sS -K - --connect-timeout 10 -o "$TMP/response" -w '%{http_code}' --upload-file "$1" "$2" || true
}

upload_layer() {  # layer key
  local tarball=$TMP/$1.tar.gz code
  pack_layer "$1" "$tarball"
  sha < "$tarball" | cut -d' ' -f1 > "$tarball.sha256"
  echo "$1: uploading $(du -h "$tarball" | cut -f1)"
  # The tarball first, as the checksum is what says a layer is there.
  code=$(put "$tarball" "$(url "$1" "$2")")
  case "$code" in
    201)
      code=$(put "$tarball.sha256" "$(url "$1" "$2").sha256")
      [ "$code" = 201 ] || { cat "$TMP/response" >&2; die "$1: uploading the checksum got $code"; } ;;
    409)
      echo "warning: $1 $2 has a tarball already, so another run is publishing it. If its checksum never appears, delete that package version." >&2 ;;
    *)
      cat "$TMP/response" >&2; die "$1: uploading got $code" ;;
  esac
  rm -f "$tarball" "$tarball.sha256"
}

ensure_layer() {
  local k stamp have sum
  k=$(key "$1"); stamp=$M/.layer-$1; have=$(cat "$stamp" 2>/dev/null || true)
  if [ -n "$REBUILD" ]; then
    build_layer "$1"
  else
    sum=$(published "$1" "$k")
    if [ -n "$sum" ]; then
      if [ "$have" = "$k" ]; then echo "$1: have $k"; return; fi
      fetch_layer "$1" "$k" "$sum"
    elif [ -n "$PUBLISH" ]; then
      build_layer "$1"
      # Straight away, as later steps add to these trees.
      upload_layer "$1" "$k"
    else
      if [ "$have" = "$k" ]; then echo "$1: have $k"; return; fi
      build_layer "$1"
    fi
  fi
  echo "$k" > "$stamp"
}

case "${1:-}" in
  key)
    [ $# = 2 ] || die "usage: $0 key <layer>"
    key "$2" ;;
  ensure)
    target=${2:-gems}; below "$target" >/dev/null
    [ -z "$PUBLISH" ] || { [ -n "${KOH_LAYER_USER:-}" ] && [ -n "${KOH_LAYER_TOKEN:-}" ]; } || die "KOH_LAYER_PUBLISH needs KOH_LAYER_USER and KOH_LAYER_TOKEN"
    mkdir -p "$TMP"
    for layer in $LAYERS; do
      ensure_layer "$layer"
      [ "$layer" != "$target" ] || break
    done
    rm -rf "$TMP" ;;
  fetch)
    [ $# = 2 ] || die "usage: $0 fetch <layer>"
    mkdir -p "$TMP"
    k=$(key "$2"); sum=$(published "$2" "$k")
    # The key has the compiler and SDK in it, so a moved runner image needs main to run again as well.
    [ -n "$sum" ] || die "$2 $k isn't published. Only a commit whose $2 main has built, on this runner image, can be released."
    fetch_layer "$2" "$k" "$sum"
    echo "$k" > "$M/.layer-$2"
    rm -rf "$TMP" ;;
  *)
    die "usage: $0 key <layer> | ensure [layer] | fetch <layer>" ;;
esac
