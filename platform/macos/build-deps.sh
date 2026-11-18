#!/bin/sh
# Builds the libraries in dep-versions from source into $M/deps, for the macOS version env.sh targets.
# Nothing here is installed on the machine, so what a binary needs doesn't depend on what the builder has,
# and a package manager's libraries can't raise the macOS a binary runs on.
#
# Only archives are installed, as ld64 prefers a dylib to an archive in the same directory.
set -e
K=$(cd "$(dirname "$0")/../.." && pwd); . "$K/platform/macos/env.sh"
D=$M/deps; S=$M/deps-src; PINS=$K/platform/macos/dep-versions
# Replaced rather than installed over, so nothing survives from an older pin or another target.
WANT="architecture $ARCH
target $MACOSX_DEPLOYMENT_TARGET
$(cat "$PINS")"
if [ "$(cat "$D/.pins" 2>/dev/null)" = "$WANT" ]; then echo "dependencies are up to date in $D"; exit 0; fi
rm -rf "$D" "$S"; mkdir -p "$D" "$S"
unset PKG_CONFIG_PATH CPATH LIBRARY_PATH CFLAGS CPPFLAGS LDFLAGS
export PKG_CONFIG_LIBDIR=/nonexistent
export CC="$CLANG -arch $ARCH"
export CFLAGS="-arch $ARCH"
J=$(sysctl -n hw.ncpu)

# Unpacks the pinned tarball and moves into it.
unpack() {
  # shellcheck disable=SC2046
  set -- $(awk -v n="$1" '$1 == n' "$PINS")
  cd "$S"
  curl -fsSL "$4" -o "$1.tgz"
  echo "$3  $1.tgz" | shasum -a 256 -c -
  tar xzf "$1.tgz"
  cd "$1-$2"
}
# Runs a step quietly, and shows its log if it fails.
step() {
  log=$M/deps-$1.log; shift
  "$@" >> "$log" 2>&1 || { tail -30 "$log"; echo "failed: $*"; exit 1; }
}
rm -f "$M"/deps-*.log

unpack zlib
step zlib ./configure --static --prefix="$D"
step zlib make -j"$J" install

# Its config.sub is from 2018 and doesn't know arm64.
unpack yaml
step yaml ./configure --prefix="$D" --disable-shared --enable-static --build="$(echo "$ARCH" | sed s/arm64/aarch64/)-apple-darwin"
step yaml make -j"$J" install

# For the sqlite3 gem, with the same features it turns on when it builds its own copy.
unpack sqlite-autoconf
step sqlite ./configure --prefix="$D" --disable-shared --disable-readline \
  CFLAGS="-O2 -DSQLITE_ENABLE_COLUMN_METADATA=1 -DSQLITE_ENABLE_DBSTAT_VTAB=1 -DSQLITE_ENABLE_DBPAGE_VTAB=1 -DSQLITE_ENABLE_FTS5=1 -DSQLITE_USE_URI=1"
step sqlite make -j"$J" install

# The runtime links only the decoder, which reads what the packer's zstd command wrote, so formats from before 1.0
# aren't needed. The command goes in $D/bin, which build.sh puts on the PATH for the packer.
unpack zstd
step zstd make -j"$J" -C lib libzstd.a ZSTD_LEGACY_SUPPORT=0
step zstd make -C lib install-static install-includes PREFIX="$D"
step zstd make -j"$J" -C programs zstd
mkdir -p "$D/bin"; step zstd install -m 755 programs/zstd "$D/bin/zstd"

# The Mac's own CA bundle is /etc/ssl/cert.pem, so look there and not under the build directory.
unpack openssl
step openssl env CFLAGS="-arch $ARCH" LDFLAGS="-arch $ARCH" ./Configure "darwin64-$ARCH-cc" no-shared no-module no-legacy no-engine no-apps no-tests no-docs --prefix="$D" --libdir=lib --openssldir=/etc/ssl
step openssl make -j"$J"
step openssl make install_sw

printf '%s\n' "$WANT" > "$D/.pins"
