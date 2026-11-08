#!/bin/sh
# Builds a static Ruby for macOS in the work directory, see env.sh, on the libraries from build-deps.sh.
# Needs only Xcode's command line tools.
#
# configure finds a function if the SDK declares it, and clang then imports it weakly when it's newer than the
# target. Ruby calls these without checking, so on an older macOS they jump to null. Telling configure they're
# missing makes Ruby use its fallbacks. build.sh fails on any weak import, so a new SDK can't add one unnoticed.
set -e
K=$(cd "$(dirname "$0")/../.." && pwd); . "$K/platform/macos/env.sh"; D=$M/deps
mkdir -p "$M"
sh "$K/platform/macos/build-deps.sh"
cd "$M"
if [ ! -d "ruby-$V" ]; then
  curl -fsSL "https://cache.ruby-lang.org/pub/ruby/$KOH_RUBY_SERIES/ruby-$V.tar.gz" -o r.tgz
  echo "$SHA  r.tgz" | shasum -a 256 -c -
  tar xzf r.tgz
fi
cd "ruby-$V"
unset PKG_CONFIG_PATH
export PKG_CONFIG_LIBDIR=/nonexistent
HOSTTRIPLE=$(uname -m | sed 's/arm64/aarch64/')-apple-darwin
TARGETTRIPLE=$(echo "$ARCH" | sed 's/arm64/aarch64/')-apple-darwin
BASERUBY=$(command -v ruby)
./configure --prefix="$M/ruby" --disable-shared --disable-install-doc --with-static-linked-ext \
  --without-gmp --with-out-ext=gdbm,readline,dbm,fiddle --with-opt-dir="$D" \
  --build="$HOSTTRIPLE" --host="$TARGETTRIPLE" --with-baseruby="$BASERUBY" \
  CC="clang -arch $ARCH" CFLAGS="-arch $ARCH" \
  CPPFLAGS="-arch $ARCH -I$D/include" LDFLAGS="-arch $ARCH -L$D/lib" \
  ac_cv_func_dup3=no ac_cv_func_pipe2=no > "$M/configure.log"
make -j"$(sysctl -n hw.ncpu)" > "$M/make.log" 2>&1 || { tail -25 "$M/make.log"; exit 1; }
make install > "$M/install.log" 2>&1 || { tail -30 "$M/install.log"; exit 1; }
"$M/ruby/bin/ruby" -v -ropenssl -rzlib -ryaml -e 'puts OpenSSL::OPENSSL_VERSION'
