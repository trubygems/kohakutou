# Sourced by the Windows scripts, in an MSYS2 CLANGARM64 shell. Sets the toolchain for KOH_ARCH:
# - arm64 (default): native, with CLANGARM64's clang and libraries.
# - x64: cross-built with llvm-mingw for x86_64-w64-mingw32, against MSYS2 CLANG64 libraries kept in their own prefix so
#   their headers can't shadow llvm-mingw's CRT. Runs under Prism, which runs the gems' extconf and the tests. Both are
#   pinned in x64-pins, and fetched by koh_fetch_x64.
#   In an MSYS2 CLANG64 shell instead, x64 is native, with CLANG64's clang and libraries: on an x64 machine, or on arm64
#   with the whole toolchain under Prism. That is how CI builds it.
KOH_ARCH=${KOH_ARCH:-arm64}
KOH_MU=$(cygpath -u "${KOH_WORK:-$HOME/koh}")
KOH_PINS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/x64-pins
case $KOH_ARCH-$MSYSTEM in
x64-CLANG64)
  CC=clang; CXX=clang++; DEPS=$(cygpath -u "$MINGW_PREFIX"); CROSS=; PFARCH=x86_64; DLLTOOL_M=i386:x86-64; RBPFX=x64
  KOH_PATH=/clang64/bin ;;
arm64-*)
  CC=clang; CXX=clang++; DEPS=$(cygpath -u "$MINGW_PREFIX"); CROSS=; PFARCH=aarch64; DLLTOOL_M=arm64; RBPFX=aarch64
  KOH_PATH=/clangarm64/bin ;;
x64-*)
  LLVM_MINGW=$KOH_MU/$(awk '$1 == "llvm-mingw" { sub(/\.zip$/, "", $2); print $2 }' "$KOH_PINS")
  CC=x86_64-w64-mingw32-clang; CXX=x86_64-w64-mingw32-clang++; DEPS=$KOH_MU/x64deps/clang64; PFARCH=x86_64; DLLTOOL_M=i386:x86-64; RBPFX=x64
  # Ruby's rbconfig names the compiler without a path, so gem builds need it on PATH too.
  KOH_PATH=$LLVM_MINGW/bin:/clangarm64/bin
  # config.sub knows the native side as aarch64-w64-mingw32; the native Ruby generates what miniruby would.
  CROSS="--build=aarch64-w64-mingw32 --host=x86_64-w64-mingw32 --with-baseruby=/clangarm64/bin/ruby --with-opt-dir=$(cygpath -m "$DEPS") rb_cv_msvcrt=ucrt"
  export PKG_CONFIG_LIBDIR=$DEPS/lib/pkgconfig PKG_CONFIG_PATH= ;;
*) echo "KOH_ARCH=$KOH_ARCH: expected arm64 or x64" >&2; exit 1 ;;
esac
export KOH_ARCH CC CXX
KOH_DEPS_W=$(cygpath -m "$DEPS")

# Fetches llvm-mingw and the CLANG64 packages listed in x64-pins, checking each against its sha256. Idempotent.
koh_fetch_x64() {
  [ "$KOH_ARCH" = x64 ] && [ -n "$CROSS" ] || return 0
  local dl=$KOH_MU/x64-downloads kind f sum tag u
  mkdir -p "$dl" "$KOH_MU/x64deps"
  while read -r kind f sum; do
    case $kind in
      llvm-mingw) tag=${f#llvm-mingw-}; u=https://github.com/mstorsjo/llvm-mingw/releases/download/${tag%%-*}/$f ;;
      clang64) u=https://repo.msys2.org/mingw/clang64/$f ;;
      *) continue ;;
    esac
    if [ ! -f "$dl/$f" ]; then curl -fsSL "$u" -o "$dl/$f.part" && mv "$dl/$f.part" "$dl/$f" || return 1; fi
    echo "$sum  $dl/$f" | sha256sum -c --quiet - || { rm -f "$dl/$f"; return 1; }
    case $kind in
      llvm-mingw) [ -d "$LLVM_MINGW" ] || unzip -q "$dl/$f" -d "$KOH_MU" ;;
      clang64) [ -f "$KOH_MU/x64deps/.$f" ] || { tar -xf "$dl/$f" -C "$KOH_MU/x64deps" clang64 && : > "$KOH_MU/x64deps/.$f"; } ;;
    esac
  done < "$KOH_PINS"
}
