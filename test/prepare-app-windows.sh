#!/bin/bash
# MSYS2 version of prepare-app.sh.
HERE=$(cd "$(dirname "$0")" && cd ../.. && pwd -W)
set -u
RB="$KOH_WORK/ruby-$(ruby -e 'print RUBY_VERSION')"
export PATH=$(cygpath -u "$KOH_WORK")/ruby/bin:$PATH
unset SSL_CERT_FILE CURL_CA_BUNDLE
[ ! -f koh.setup ] || sh koh.setup
if [ -f koh.install ]; then
  while read -r line; do
    case "$line" in ''|\#*) continue ;; esac
    gem_line=${line#--force }
    # shellcheck disable=SC2086
    ruby "$RB/bin/gem" install --no-document --install-dir "$(cygpath -u "$KOH_WORK")/gems" --platform ruby $gem_line
  done < koh.install
fi
