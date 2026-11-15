#!/bin/bash
# Pins MSYS2's packages, which setup-msys2 installs from a rolling repository, to the versions a known-good run had.
#
#   msys2-lock.sh record <file>   writes the installed packages the Ruby layer key hashes, as `pacman -Q` prints them
#   msys2-lock.sh apply           installs platform/windows/msys2-$KOH_ARCH.lock's versions from repo.msys2.org,
#                                 when there is one; a no-op otherwise
#
# repo.msys2.org keeps superseded package files, so a lock stays installable after MSYS2 moves on. To move the
# toolchain, record from a green run (the "msys2-packages" log) into the lock file and commit it.
set -euo pipefail
cd "$(dirname "$0")/../.."
# The same packages native-layers.sh hashes into the windows-ruby key.
installed() { pacman -Q | grep -E '^(msys2-|mingw-w64-clang-(aarch64|x86_64)-)' || true; }

case "${1:-}" in
  record)
    installed > "$2"
    echo "$(wc -l < "$2" | tr -d " ") packages:"; cat "$2" ;;
  apply)
    lock=platform/windows/msys2-${KOH_ARCH:-arm64}.lock
    [ -f "$lock" ] || { echo "no $lock, so MSYS2's packages are as setup-msys2 left them"; exit 0; }
    case "${KOH_ARCH:-arm64}" in x64) repo=clang64 ;; *) repo=clangarm64 ;; esac
    urls=()
    while read -r name ver; do
      case "$name" in ''|'#'*) continue ;; esac
      [ "$(pacman -Q "$name" 2>/dev/null | cut -d' ' -f2)" != "$ver" ] || continue
      case "$name" in
        mingw-w64-*) urls+=("https://repo.msys2.org/mingw/$repo/$name-$ver-any.pkg.tar.zst") ;;
        # MSYS2's own packages are x86_64 on arm64 too; the few without native code are -any.
        *) a=$(pacman -Qi "$name" 2>/dev/null | sed -n 's/^Architecture *: //p'); a=${a:-x86_64}
           urls+=("https://repo.msys2.org/msys/x86_64/$name-$ver-$a.pkg.tar.zst") ;;
      esac
    done < "$lock"
    if [ ${#urls[@]} -gt 0 ]; then
      printf 'pinning %s\n' "${urls[@]}"
      pacman -U --noconfirm --needed "${urls[@]}"
    fi
    # Anything installed that the lock doesn't name changes the layer key, so say so rather than guess at removing it.
    extra=$(installed | cut -d' ' -f1 | grep -vxF -f <(grep -v '^#' "$lock" | cut -d' ' -f1) || true)
    [ -z "$extra" ] || { echo "not in $lock:"; echo "$extra"; }
    echo "pinned to $lock" ;;
  *) echo "usage: $0 record <file> | apply" >&2; exit 2 ;;
esac
