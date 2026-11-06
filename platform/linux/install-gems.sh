#!/bin/sh
# Installs the pact binaries' gems to /gems, and whichever of them are already there it leaves.
# Runs when building the gems-broker layer, and from prepare.sh for an image without them.
export PATH=/opt/ruby/bin:$PATH
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
GI="gem install --no-document --install-dir /gems --platform ruby"
# The VFS links libsqlite3, so the sqlite3 gem must share it rather than vendor a second copy.
[ -d /gems/gems/sqlite3-2.10.2 ] || $GI sqlite3 -v 2.10.2 -- --enable-system-libraries
# --disable-clean keeps nokogiri's static libxml2 and libxslt for our link.
ls /gems/gems/nokogiri-*/ports/*/libxml2/*/lib/libxml2.a >/dev/null 2>&1 || $GI --force nokogiri -v 1.19.7 -- --disable-clean
[ -d /gems/gems/pact_broker-2.122.0 ] || $GI puma:8.0.2 pact_broker:2.122.0 pact_broker-client:1.78.0
# pact_broker requires padrino-core but declares it only in its Gemfile, as a pre-release.
[ -d /gems/gems/padrino-core-0.16.0.pre4 ] || $GI padrino-core -v 0.16.0.pre4
# pact-ffi ships only as platform gems, each holding a shared library, which a static binary can
# not load. So its dependency builds from source, and the same version of the library links in.
[ -d /gems/gems/ffi-1.17.4 ] || $GI ffi -v 1.17.4
ARCH=$(ruby -e "print RbConfig::CONFIG[%q(arch)]")
[ -d /gems/gems/pact-ffi-0.5.8.1-$ARCH ] || gem install --no-document --install-dir /gems --ignore-dependencies --platform $ARCH pact-ffi -v 0.5.8.1
L=/gems/static-libs; mkdir -p $L
if [ ! -f $L/libpact_ffi.a ]; then
  A=libpact_ffi-linux-$(uname -m)-musl.a.gz; U=https://github.com/pact-foundation/pact-reference/releases/download/libpact_ffi-v0.5.8/$A
  ( cd $L && curl -fsSL -O $U && curl -fsSL -O $U.sha256 && sha256sum -c $A.sha256 && gunzip -c $A > libpact_ffi.a && rm $A $A.sha256 )
fi
sh "$HERE/../hold-gems.sh" /gems
