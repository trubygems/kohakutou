#!/bin/bash
# Installs the pact binaries' gems to $KOH_WORK/gems and their static library to $KOH_WORK/static-libs, and whichever of
# them are already there it leaves. In an MSYS2 CLANGARM64 shell, for KOH_ARCH (see env.sh). Runs when building the gems
# layer, see ../native-layers.sh, and from build.sh.
HERE=$(cd "$(dirname "$0")" && pwd -W); K=$(cd "$HERE/../.." && pwd -W)
M=$(cygpath -m "${KOH_WORK:-$HOME/koh}")
unset GEM_HOME GEM_PATH RUBYOPT RUBYLIB
# A runner may point these at a file only its own shell can see; this MSYS2 has its own /tmp and its own CA bundle.
unset SSL_CERT_FILE CURL_CA_BUNDLE
. "$(cygpath -u "$HERE")/env.sh"
export PATH=$(cygpath -u "$M")/ruby/bin:$KOH_PATH:$PATH
set -e
RB=$M/ruby-$(ruby -e 'print RUBY_VERSION')
gem() { ruby $RB/bin/gem "$@"; }
GI="install --no-document --install-dir $M/gems --platform ruby"
# System libxml2 and libxslt, as nokogiri's own build of them expects a Unix toolchain here.
[ -d $M/gems/gems/sqlite3-2.10.2 ] || gem $GI sqlite3 -v 2.10.2 -- --enable-system-libraries
[ -d $M/gems/gems/bcrypt-3.1.22 ] || gem $GI bcrypt -v 3.1.22
[ -d $M/gems/gems/msgpack-1.8.7 ] || gem $GI msgpack -v 1.8.7
[ -d $M/gems/gems/pact_broker-client-1.78.0 ] || gem $GI pact_broker-client:1.78.0
ls -d $M/gems/gems/nokogiri-* >/dev/null 2>&1 || gem $GI --force nokogiri -v 1.19.7 -- --use-system-libraries
# Nokogiri builds its bundled libraries with mini_portile2; aarch64 Windows needs host normalization.
for mp in "$M"/gems/gems/mini_portile2-*/; do
  [ -d "$mp" ] || continue
  (cd "$mp" && patch -p1 -N --silent --forward < "$K/platform/windows/patches/mini-portile-llvm-windows-triple.patch") || true
done
[ -d $M/gems/gems/pact_broker-2.122.0 ] || gem $GI puma:8.0.2 pact_broker:2.122.0
[ -d $M/gems/gems/railties-8.1.4.1 ] || gem $GI railties -v 8.1.4.1
[ -d $M/gems/gems/activerecord-8.1.4.1 ] || gem $GI activerecord -v 8.1.4.1
[ -d $M/gems/gems/actionpack-8.1.4.1 ] || gem $GI actionpack -v 8.1.4.1
[ -d $M/gems/gems/tzinfo-data-1.2026.6 ] || gem $GI tzinfo-data -v 1.2026.6
[ -d $M/gems/gems/padrino-core-0.16.0.pre4 ] || gem $GI padrino-core -v 0.16.0.pre4
# Install pg against MSYS2 PostgreSQL 18. pg_config finds its prefix from where it is, so x64's runs from its own.
[ -d $M/gems/gems/pg-1.7.0 ] || gem $GI pg -v 1.7.0 -- --with-pg-config=$KOH_DEPS_W/bin/pg_config --with-pg-include=$KOH_DEPS_W/include --with-pg-lib=$KOH_DEPS_W/lib
# As in ../linux/prepare.sh. Only the x64 gem is published, and only its Ruby is used, with the static library below.
[ -d $M/gems/gems/ffi-1.17.4 ] || gem $GI ffi -v 1.17.4
[ -d $M/gems/gems/pact-ffi-0.5.8.1-x64-mingw-ucrt ] || gem install --no-document --install-dir $M/gems --ignore-dependencies --platform x64-mingw-ucrt pact-ffi -v 0.5.8.1
KOH_GEM="ruby $RB/bin/gem" sh $K/platform/hold-gems.sh $M/gems
L=$M/static-libs; mkdir -p $L
if [ ! -f $L/pact_ffi.lib ]; then
  F=pact_ffi-windows-$PFARCH.lib.gz; U=https://github.com/pact-foundation/pact-reference/releases/download/libpact_ffi-v0.5.8/$F
  ( cd $L && curl -fsSL -O $U && curl -fsSL -O $U.sha256 && sha256sum -c $F.sha256 && gunzip -c $F > pact_ffi.lib && rm $F $F.sha256 )
fi
