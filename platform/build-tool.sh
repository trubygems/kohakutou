#!/bin/sh
# Makes the koh binary: a prebuilt runtime with the packer and all of Ruby's stdlib in its database. It can then pack
# an app on a machine with no Ruby or compiler, from the stdlib inside it and onto the runtime it's running as.
#
# usage: build-tool.sh <runtime> <out>, with Ruby on the PATH. That has to be the Ruby the runtime was linked from.
#
# Not trimmed, as what's in it is what an app gets, and an app can still trim its own. No koh.selfruby either, as that
# changes rbconfig.rb, which apps would inherit.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# macOS's Ruby keeps its extensions in these, which the runtime has linked in.
SKIP=""
[ "$(uname)" != Darwin ] || SKIP="--skip-ext bundle,dylib"
CA=/etc/ssl/cert.pem
# Windows has the same in these, and MSYS2 has its own CA bundle.
if [ -n "${MSYSTEM:-}" ]; then SKIP="--skip-ext dll,exe,lib,def"; CA=$(cygpath -m "$MINGW_PREFIX/etc/ssl/cert.pem"); fi
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/app/runtime" "$W/gems"
cp "$ROOT/exe/koh" "$W/app/main.rb"
cp -R "$ROOT/lib" "$W/app/lib"
cp "$ROOT/runtime/boot.rb" "$ROOT/runtime/rubygems_hook.rb" "$W/app/runtime/"
ruby "$ROOT/exe/koh" pack --gems "$W/gems" --app "$W/app" --out "$W/db" --compress --ca-file "$CA" $SKIP
ruby "$ROOT/exe/koh" join "$1" "$W/db" "$2"
