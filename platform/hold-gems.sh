#!/bin/sh
# usage: hold-gems.sh <gem dir>
# KOH_GEM is the command to run gem with, default gem.
# rdoc 8 needs rbs, and through it prism >= 1.6. Ruby 3.4 ships prism 1.5.3, and a binary can't use the
# prism gem instead, as its core is inside libruby. tins and railties reach rdoc only through irb, which
# accepts older ones. gem install can't hold a dependency back, so swap rdoc after the fact, on every
# Ruby so that they all pack the same gems. The packer still fails if anything else needs a newer prism.
set -e
G=$1; GEM=${KOH_GEM:-gem}
[ -n "$(find "$G/gems" -maxdepth 1 \( -name 'rdoc-[89].*' -o -name 'rdoc-[1-9][0-9].*' \))" ] || exit 0
$GEM install --no-document --install-dir "$G" --platform ruby rdoc:7.2.0
$GEM uninstall --install-dir "$G" --all --ignore-dependencies --executables --version '>= 8' rdoc
