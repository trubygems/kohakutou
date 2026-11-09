#!/bin/sh
# Installs the pact binaries' gems to $KOH_WORK/gems and their static library to $KOH_WORK/static-libs, and whichever of
# them are already there it leaves. Runs when building the gems layer, see ../native-layers.sh, and from build.sh.
K=$(cd "$(dirname "$0")/../.." && pwd)
. "$K/platform/macos/env.sh"; D=$M/deps
export PATH=$M/ruby/bin:$D/bin:$PATH PKG_CONFIG_LIBDIR=/nonexistent
# Patch macOS Ruby rbconfig at runtime so native extension Makefiles use xcrun from PATH instead of an absolute /usr/bin/xcrun.
export RUBYOPT=-r$K/platform/macos/rbconfig_patch.rb
# Native extensions invoke xcrun/make, which must run through the native arm64 toolchain under Rosetta.
if [ "$ARCH" = x86_64 ] && arch -arm64 /usr/bin/make >/dev/null 2>&1; then
  export MAKE="arch -arm64 /usr/bin/make"
else
  export MAKE="make"
fi
GI="gem install --no-document --install-dir $M/gems --platform ruby"
set -e
[ "$(ruby -e 'print RUBY_VERSION')" = "$V" ] || { echo "$M/ruby isn't Ruby $V, so run build-ruby.sh or use another KOH_WORK"; exit 1; }
mkdir -p $D/bin
# nokogiri's installer unpacks with xzcat, which macOS doesn't have, though its tar reads xz. Building xz instead
# would put a liblzma where nokogiri's extconf finds and links it.
printf '#!/bin/sh\nexec /usr/bin/tar -cf - "@$1"\n' > $D/bin/xzcat; chmod +x $D/bin/xzcat
# Ruby and gem native builds invoke xcrun, whose libxcrun is arm64-only and cannot load in an x86_64 process.
[ -L $D/bin/xcrun ] || {
  if [ "$ARCH" = x86_64 ] && arch -arm64 /usr/bin/xcrun --version >/dev/null 2>&1; then
    printf '#!/bin/sh\nexec arch -arm64 /usr/bin/xcrun "$@"\n' > $D/bin/xcrun
  else
    printf '#!/bin/sh\nexec /usr/bin/xcrun "$@"\n' > $D/bin/xcrun
  fi
  chmod +x $D/bin/xcrun
}
echo "which xcrun: $(which -a xcrun)"
echo "xcrun version:"; xcrun --version 2>&1 | head -3
[ -d $M/gems/gems/sqlite3-2.10.2 ] || CC="$CLANG -arch $ARCH ${SDKROOT:+-isysroot $SDKROOT}" $GI sqlite3 -v 2.10.2 -- --enable-system-libraries --with-sqlite3-dir=$D
[ -d $M/gems/gems/pact_broker-client-1.78.0 ] || $GI pact_broker-client:1.78.0
ls $M/gems/gems/nokogiri-*/ports/*/libxml2/*/lib/libxml2.a >/dev/null 2>&1 || $GI --force nokogiri -v 1.19.7 -- --disable-clean
[ -d $M/gems/gems/pact_broker-2.122.0 ] || $GI puma:8.0.2 pact_broker:2.122.0
[ -d $M/gems/gems/padrino-core-0.16.0.pre4 ] || $GI padrino-core -v 0.16.0.pre4
# As in ../linux/prepare.sh, the gem for its Ruby and the static build of the same library version.
[ -d $M/gems/gems/ffi-1.17.4 ] || $GI ffi -v 1.17.4
[ -d $M/gems/gems/pact-ffi-0.5.8.1-$ARCH-darwin ] || gem install --no-document --install-dir $M/gems --ignore-dependencies --platform $ARCH-darwin pact-ffi -v 0.5.8.1
sh $K/platform/hold-gems.sh $M/gems
L=$M/static-libs; mkdir -p $L
if [ ! -f $L/libpact_ffi.a ]; then
  F=libpact_ffi-macos-$(echo "$ARCH" | sed s/arm64/aarch64/).a.gz; U=https://github.com/pact-foundation/pact-reference/releases/download/libpact_ffi-v0.5.8/$F
  ( cd $L && curl -fsSL -O $U && curl -fsSL -O $U.sha256 && shasum -a 256 -c $F.sha256 && gunzip -c $F > libpact_ffi.a && rm $F $F.sha256 )
fi
