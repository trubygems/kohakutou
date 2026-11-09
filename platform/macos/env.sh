# Sourced by the macOS scripts, with K set to the repository's root. Sets:
#   V, SHA  the Ruby version for KOH_RUBY_SERIES (default 4.0), from ../ruby-versions, and its checksum
#   M       the work directory, default one per architecture and series, as Ruby's prefix is fixed inside it
#   MACOSX_DEPLOYMENT_TARGET  the oldest macOS to build for, or KOH_MACOS_MIN. arm64 Macs start at 11. x86-64 stays
#           at 13 until a runner that old can show an older target works. Under Rosetta, uname says x86_64.
#   PATH    the system's directories only
#   ARCH    the architecture to build for, from KOH_ARCH if set (Rosetta pass-through) or uname -m.
export KOH_RUBY_SERIES=${KOH_RUBY_SERIES:-4.0}
V=$(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $2 }' "$K/platform/ruby-versions")
SHA=$(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $3 }' "$K/platform/ruby-versions")
[ -n "$V" ] || { echo "KOH_RUBY_SERIES=$KOH_RUBY_SERIES isn't in platform/ruby-versions" >&2; exit 1; }
ARCH=${KOH_ARCH:-$(uname -m)}
case "$ARCH" in
  x86_64|arm64) ;;
  *) echo "KOH_ARCH=$ARCH isn't x86_64 or arm64" >&2; exit 1 ;;
esac
case "$ARCH" in x86_64) MACOSX_DEPLOYMENT_TARGET=${KOH_MACOS_MIN:-12.2} ;; *) MACOSX_DEPLOYMENT_TARGET=${KOH_MACOS_MIN:-12.2} ;; esac
export MACOSX_DEPLOYMENT_TARGET
M=${KOH_WORK:-$HOME/.cache/kohakutou/macos-$ARCH-$KOH_RUBY_SERIES}
# Full Xcode has a universal libxcrun, so Rosetta can invoke xcrun for x86_64 gem builds.
if [ "$ARCH" = x86_64 ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset RUBYOPT RUBYLIB
# When this shell is a Rosetta translation (host is arm64 but uname says x86_64), /usr/bin/clang and xcrun
# are arm64 binaries the translated shell cannot exec directly. Fall back to the native arm64 tools via arch.
# When targeting x86_64 from an arm64 host under Rosetta, the translated (x86_64) xcode tools and
# their libxcrun are arm64-only and fail to load. Prefer the native arm64 toolchain there; stay native
# when building for arm64, or when arm64 tools aren't available (a real Intel host).
if [ "$ARCH" = x86_64 ] && arch -arm64 /usr/bin/clang --version >/dev/null 2>&1; then
  CLANG="arch -arm64 /usr/bin/clang"
  XCRUN="arch -arm64 /usr/bin/xcrun"
else
  if clang --version >/dev/null 2>&1; then CLANG=clang; else CLANG="arch -arm64 /usr/bin/clang"; fi
  if xcrun --show-sdk-version >/dev/null 2>&1; then XCRUN=xcrun; else XCRUN="arch -arm64 /usr/bin/xcrun"; fi
fi
export CLANG XCRUN
SDK_VERSION=$($XCRUN --show-sdk-version 2>/dev/null || echo 15.0)
export SDK_VERSION
# Tell the compiler where the SDK is so it doesn't call xcrun itself; that fails when an arm64-only
# toolchain runs under Rosetta for an x86_64 build.
SDK_PATH=$($XCRUN --show-sdk-path 2>/dev/null || true)
if [ -n "$SDK_PATH" ]; then export SDKROOT=$SDK_PATH; fi
D=$M/deps
mkdir -p "$D/bin" 2>/dev/null || true
if [ ! -x "$D/bin/xcrun" ]; then
  if [ "$ARCH" = x86_64 ] && arch -arm64 /usr/bin/xcrun --version >/dev/null 2>&1; then
    printf '#!/bin/sh\nexec arch -arm64 /usr/bin/xcrun "$@"\n' > "$D/bin/xcrun"
  else
    printf '#!/bin/sh\nexec /usr/bin/xcrun "$@"\n' > "$D/bin/xcrun"
  fi
  chmod +x "$D/bin/xcrun" 2>/dev/null || true
fi
export PATH="$M/deps/bin:$PATH"

export ARCH
