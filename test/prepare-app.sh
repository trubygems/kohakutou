#!/bin/sh
# Runs in an app's directory: its koh.setup, and its koh.install lines that haven't been installed.
# Used by test/inner.sh for each build, and for the gems-test layer, which has them all installed.
export PATH=/opt/ruby/bin:$PATH KOH_LIBDIR=${KOH_LIBDIR:-/gems/static-libs}
GI="gem install --no-document --install-dir /gems --platform ruby"
mkdir -p "$KOH_LIBDIR" /gems/.installed
[ ! -f koh.setup ] || sh koh.setup || exit 1
[ -f koh.install ] || exit 0
while read -r line; do
  case "$line" in ''|\#*) continue ;; esac
  stamp=/gems/.installed/$(printf '%s' "$line" | cksum | cut -d' ' -f1)
  [ -f "$stamp" ] && continue
  # shellcheck disable=SC2086
  $GI $line || exit 1
  : > "$stamp"
done < koh.install
