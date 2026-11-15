# Sourced by the Windows scripts, in an MSYS2 shell whose clang targets KOH_ARCH, so every build is native:
# - arm64 (default): CLANGARM64, with its clang and libraries.
# - x64: CLANG64, with its clang and libraries: on an x64 machine, or on arm64 with the whole toolchain under Prism.
#   That is how CI builds it.
KOH_ARCH=${KOH_ARCH:-arm64}
case $KOH_ARCH-$MSYSTEM in
x64-CLANG64) PFARCH=x86_64; DLLTOOL_M=i386:x86-64; RBPFX=x64; KOH_PATH=/clang64/bin ;;
arm64-*) PFARCH=aarch64; DLLTOOL_M=arm64; RBPFX=aarch64; KOH_PATH=/clangarm64/bin ;;
x64-*) echo "KOH_ARCH=x64 builds in an MSYS2 CLANG64 shell, not $MSYSTEM" >&2; exit 1 ;;
*) echo "KOH_ARCH=$KOH_ARCH: expected arm64 or x64" >&2; exit 1 ;;
esac
CC=clang; CXX=clang++; DEPS=$(cygpath -u "$MINGW_PREFIX")
export KOH_ARCH CC CXX
KOH_DEPS_W=$(cygpath -m "$DEPS")
