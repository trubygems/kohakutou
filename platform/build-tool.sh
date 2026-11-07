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
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/app/runtime" "$W/gems"
cp "$ROOT/tool/main.rb" "$W/app/main.rb"
: > "$W/app/koh.gems"
cp -R "$ROOT/lib" "$W/app/lib"
cp "$ROOT/runtime/boot.rb" "$ROOT/runtime/rubygems_hook.rb" "$W/app/runtime/"
ruby "$ROOT/bin/koh-pack" pack --gems "$W/gems" --app "$W/app" --out "$W/db" --compress --ca-file /etc/ssl/cert.pem $SKIP
ruby "$ROOT/bin/koh-pack" join "$1" "$W/db" "$2"
