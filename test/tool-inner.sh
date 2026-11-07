#!/bin/sh
# Runs inside the bare image, driven by test/tool.sh, or on a Mac with those tools off the PATH, driven by test/native.sh.
# Stops at the first thing that's wrong.
set -eu
fail() { echo "FAIL $*"; exit 1; }
APPS=${KOH_TOOL_APPS:-/apps}

# There's no testing "no compiler" where there is one.
for t in ruby gem gcc cc sqlite3; do
  if command -v "$t" >/dev/null; then fail "$t is here"; fi
done

echo "koh $(koh --version)"
mkdir -p out

package() {  # <app>
  koh install --gems "gems-$1" --app "$APPS/$1"
  koh fits --gems "gems-$1" --app "$APPS/$1"
  koh build --gems "gems-$1" --app "$APPS/$1" --out "out/$1-tool"
}
package cli
package stdlib
package bundled

# With no flags, from inside the app, as someone would run it. Building again mustn't pack the first binary.
cp -R "$APPS/bundled" bundled-here
(
  cd bundled-here
  koh install
  koh build
  [ -x hello-bundled ] || fail "build didn't name the binary from koh.yml"
  set -- $(ls -l hello-bundled); first=$5
  koh build
  set -- $(ls -l hello-bundled); [ "$5" = "$first" ] || fail "the second build grew from $first to $5"
  [ "$(./hello-bundled | tr -d '\r')" = "$(tr -d '\r' < koh.expect)" ] || fail "hello-bundled gave the wrong output"
)

refuses() {  # <text it has to say> <command...>
  want=$1; shift
  if out=$("$@" 2>&1); then fail "$* should have refused"; fi
  case "$out" in
    *"$want"*) echo "refuses: $want" ;;
    *) fail "$* said: $out" ;;
  esac
}
refuses 'has a native extension' koh install --gems gems-sinatra --app "$APPS/sinatra"
refuses 'the app has a koh.static' koh build --gems gems-ffi --app "$APPS/ffi" --out out/ffi
refuses 'the app has a koh.static' koh fits --gems gems-ffi --app "$APPS/ffi"

# A gem with an extension already installed, as install would have stopped before one.
mkdir -p native/specifications native/gems/fake-1.0 native-app
cat > native/specifications/fake-1.0.gemspec <<'SPEC'
Gem::Specification.new { |s| s.name = 'fake'; s.version = '1.0'; s.summary = 'x'; s.authors = ['x']; s.extensions = ['ext/extconf.rb'] }
SPEC
echo fake > native-app/koh.gems
echo 'puts 1' > native-app/main.rb
refuses 'fake-1.0 has a native extension' koh build --gems native --app native-app --out out/native
refuses 'fake-1.0 has a native extension' koh fits --gems native --app native-app
if [ -e out/native ] || [ -e out/ffi ]; then fail "a refused build left a binary"; fi

mkdir -p empty-gems unknown-key
refuses "isn't installed" koh fits --gems empty-gems --app "$APPS/bundled"
echo 'targets: [linux]' > unknown-key/koh.yml
refuses 'unknown key targets' koh fits --app unknown-key
refuses 'has nothing to run' koh build --gems empty-gems --app empty-gems --out out/nothing
echo "tool checks passed"
