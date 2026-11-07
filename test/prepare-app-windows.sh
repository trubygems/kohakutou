#!/bin/bash
set -u
RUBY=$(cygpath -u "$KOH_WORK")
RB="$RUBY/ruby-$(ruby -e 'print RUBY_VERSION')"
export PATH="$RUBY/ruby/bin:$PATH"
unset SSL_CERT_FILE CURL_CA_BUNDLE
# koh.setup targets the app's original platform (often Linux/Alpine) and is not portable here.
if [ -f koh.install ]; then
  while read -r line; do
    case "$line" in ''|\#*) continue ;; esac
    gem_line=${line#--force }
    # shellcheck disable=SC2086
    ruby "$RUBY/ruby/bin/gem" install --no-document --install-dir "$RUBY/gems" --platform ruby $gem_line
  done < koh.install
fi
