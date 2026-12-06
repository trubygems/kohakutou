#!/bin/sh
# usage: hold-gems.sh <gem dir>
# KOH_GEM is the command to run gem with, default gem.
# gem install can't hold a dependency back, so these are swapped after the fact, on every Ruby so that they all
# pack the same gems.
set -e
G=$1; GEM=${KOH_GEM:-gem}

# Whether any of the gem dirs given by name patterns is there.
has() { [ -n "$(find "$G/gems" -maxdepth 1 \( "$@" \))" ]; }

# hold <gem> <version> <newer>: installs <version> and removes what <newer> matches, as gem uninstall --version takes it.
hold() {
  $GEM install --no-document --install-dir "$G" --platform ruby "$1:$2"
  $GEM uninstall --install-dir "$G" --all --ignore-dependencies --executables --version "$3" "$1"
}

# rdoc 8 needs rbs, and through it prism >= 1.6. Ruby 3.4 ships prism 1.5.3, and a binary can't use the
# prism gem instead, as its core is inside libruby. tins and railties reach rdoc only through irb, which
# accepts older ones. The packer still fails if anything else needs a newer prism.
! has -name 'rdoc-[89].*' -o -name 'rdoc-[1-9][0-9].*' || hold rdoc 7.2.0 '>= 8'

# semantic_logger 5.3 dropped Loggable::ClassMethods, which pact_broker 2.122.0 includes, so the broker
# fails to load. pact_broker asks for ~> 5.0, which 5.2.0 meets.
! has -name 'semantic_logger-5.[3-9]*' -o -name 'semantic_logger-5.[1-9][0-9]*' || hold semantic_logger 5.2.0 '> 5.2.0'
