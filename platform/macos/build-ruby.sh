#!/bin/sh
# Builds a static Ruby for macOS in the work directory, see env.sh, on the libraries from build-deps.sh.
# Needs only Xcode's command line tools.
#
# configure finds a function if the SDK declares it, and clang then imports it weakly when it's newer than the
# target. Ruby calls these without checking, so on an older macOS they jump to null. Telling configure they're
# missing makes Ruby use its fallbacks. build.sh fails on any weak import, so a new SDK can't add one unnoticed.
set -e
unset RUBYOPT RUBYLIB
K=$(cd "$(dirname "$0")/../.." && pwd); . "$K/platform/macos/env.sh"; D=$M/deps
mkdir -p "$M"
sh "$K/platform/macos/build-deps.sh"
echo "deps openssl headers: $(ls "$D/include/openssl" 2>/dev/null | wc -l)"
echo "deps libssl: $(ls "$D/lib/libssl.a" 2>/dev/null)"
cd "$M"
if [ ! -d "ruby-$V" ]; then
  curl -fsSL "https://cache.ruby-lang.org/pub/ruby/$KOH_RUBY_SERIES/ruby-$V.tar.gz" -o r.tgz
  echo "$SHA  r.tgz" | shasum -a 256 -c -
  tar xzf r.tgz
fi
cd "ruby-$V"
unset PKG_CONFIG_PATH
export PKG_CONFIG_LIBDIR="$D/lib/pkgconfig"
# From a native shell on another architecture (arm64 building x86_64), say which one, or configure takes the
# shell's. The compiler runs natively and only miniruby and the tests are translated.
[ "$(uname -m)" = "$ARCH" ] || WITH_ARCH=--with-arch=$ARCH
./configure $WITH_ARCH --prefix="$M/ruby" --disable-shared --disable-install-doc --disable-dtrace --with-static-linked-ext \
  --without-gmp --with-out-ext=gdbm,readline,dbm,fiddle --with-opt-dir="$D" --with-openssl-dir="$D" \
  CC="$CLANG -arch $ARCH ${SDKROOT:+-isysroot $SDKROOT}" CFLAGS="-arch $ARCH ${SDKROOT:+-isysroot $SDKROOT}" \
  CPPFLAGS="-arch $ARCH -I$D/include ${SDKROOT:+-isysroot $SDKROOT}" LDFLAGS="-arch $ARCH -L$D/lib ${SDKROOT:+-isysroot $SDKROOT}" \
  ac_cv_func_dup3=no ac_cv_func_pipe2=no > "$M/configure.log"
make -j"$(sysctl -n hw.ncpu)" > "$M/make.log" 2>&1 || { tail -25 "$M/make.log"; exit 1; }
make install > "$M/install.log" 2>&1 || { tail -30 "$M/install.log"; exit 1; }
if ! "$M/ruby/bin/ruby" -v -ropenssl -rzlib -ryaml -e 'puts OpenSSL::OPENSSL_VERSION'; then
  echo "ERROR: Ruby did not build with OpenSSL"
  echo "installed openssl files:"; find "$M/ruby" -name 'openssl*' -print
  echo "make.log openssl-related lines:"; grep -n -i "openssl" "$M/make.log" | head -80
  echo "mkmf.log tail:"; tail -50 "$M/ruby-"*"/ext/openssl/mkmf.log"
  echo "install.log tail:"; tail -20 "$M/install.log"
  exit 1
fi
