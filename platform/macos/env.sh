# Sourced by the macOS scripts, with K set to the repository's root. Sets:
#   V, SHA  the Ruby version for KOH_RUBY_SERIES (default 4.0), from ../ruby-versions, and its checksum
#   M       the work directory, default one per architecture and series, as Ruby's prefix is fixed inside it
#   MACOSX_DEPLOYMENT_TARGET  the oldest macOS to build for, or KOH_MACOS_MIN, 12.2 for both architectures
#   SDKROOT, SDK_VERSION  the SDK, so the compiler doesn't look it up itself
#   PATH    the system's directories only
#   ARCH    the architecture to build for, KOH_ARCH or uname -m. On an arm64 Mac, KOH_ARCH=x86_64 cross-builds from
#           the native shell: the compiler runs natively, and only miniruby, the tests and the gem installs run
#           under Rosetta.
export KOH_RUBY_SERIES=${KOH_RUBY_SERIES:-4.0}
V=$(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $2 }' "$K/platform/ruby-versions")
SHA=$(awk -v s="$KOH_RUBY_SERIES" '$1 == s { print $3 }' "$K/platform/ruby-versions")
[ -n "$V" ] || { echo "KOH_RUBY_SERIES=$KOH_RUBY_SERIES isn't in platform/ruby-versions" >&2; exit 1; }
ARCH=${KOH_ARCH:-$(uname -m)}
case "$ARCH" in
  x86_64|arm64) ;;
  *) echo "KOH_ARCH=$ARCH isn't x86_64 or arm64" >&2; exit 1 ;;
esac
export MACOSX_DEPLOYMENT_TARGET=${KOH_MACOS_MIN:-12.2}
M=${KOH_WORK:-$HOME/.cache/kohakutou/macos-$ARCH-$KOH_RUBY_SERIES}
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
unset RUBYOPT RUBYLIB
CLANG=clang
SDK_VERSION=$(xcrun --show-sdk-version) && SDKROOT=$(xcrun --show-sdk-path) || { echo "xcrun can't find a macOS SDK" >&2; exit 1; }
# The x86-64 Ruby runs translated on arm64 and starts make and clang for gem extensions. /usr/bin's are universal shims,
# so a translated caller gets their x86-64 half, which loads libxcrun, and the command line tools' libxcrun is arm64-only
# (macOS 27 on). The tools those shims lead to are arm64-only, so putting them first runs them natively from any caller.
# SDKROOT, exported below, means clang never asks xcrun for the SDK.
if [ "$ARCH" = x86_64 ] && [ "$(uname -m)" = arm64 ]; then
  PATH=$(dirname "$(xcrun -f clang)"):$(dirname "$(xcrun -f make)"):$PATH
  # nokogiri gives libxml2's configure /usr/bin's ar and ranlib unless these are set.
  AR=$(xcrun -f ar) RANLIB=$(xcrun -f ranlib)
  export AR RANLIB
fi
export CLANG SDK_VERSION SDKROOT
D=$M/deps
export ARCH
