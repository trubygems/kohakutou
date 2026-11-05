#!/bin/sh
# Builds a static Ruby for macOS in $KOH_WORK. Needs Xcode's tools and Homebrew's
# openssl@3, sqlite, libyaml and zlib.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${KOH_WORK:-$HOME/.cache/kohakutou/macos}; D=$WORK/deps
mkdir -p "$D/lib" "$D/include" "$WORK"
# ld64 prefers a dylib to an archive in the same directory, and the binary has to stand alone.
# So the link only gets to see a directory of archives.
for f in openssl@3:ssl openssl@3:crypto sqlite:sqlite3 libyaml:yaml zlib:z; do
  ln -sf "/opt/homebrew/opt/${f%:*}/lib/lib${f#*:}.a" "$D/lib/"
done
ln -sfh /opt/homebrew/opt/openssl@3/include/openssl "$D/include/openssl"
for h in sqlite:sqlite3.h sqlite:sqlite3ext.h libyaml:yaml.h zlib:zlib.h zlib:zconf.h; do
  ln -sf "/opt/homebrew/opt/${h%:*}/include/${h#*:}" "$D/include/"
done
cd "$WORK"
[ -d ruby-4.0.9 ] || curl -fsSL https://cache.ruby-lang.org/pub/ruby/4.0/ruby-4.0.9.tar.gz | tar xz
cd ruby-4.0.9
unset PKG_CONFIG_PATH
export PKG_CONFIG_LIBDIR=/nonexistent MACOSX_DEPLOYMENT_TARGET=13.0
./configure --prefix="$WORK/ruby" --disable-shared --disable-install-doc --with-static-linked-ext \
  --without-gmp --with-out-ext=gdbm,readline,dbm,fiddle --with-opt-dir="$D" \
  CPPFLAGS="-I$D/include" LDFLAGS="-L$D/lib" > "$WORK/configure.log"
make -j"$(sysctl -n hw.ncpu)" > "$WORK/make.log" 2>&1 || { tail -25 "$WORK/make.log"; exit 1; }
make install > "$WORK/install.log" 2>&1 || { tail -30 "$WORK/install.log"; exit 1; }
"$WORK/ruby/bin/ruby" -v -ropenssl -rzlib -ryaml -e 'puts OpenSSL::OPENSSL_VERSION'
