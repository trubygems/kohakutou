#!/bin/sh
# Runs inside the Ruby image, driven by test/build.sh. Apps are in /apps/<name>, binaries go to /out.
# One app failing to build doesn't stop the others, as run.sh reports each one.
export PATH=/opt/ruby/bin:$PATH KOH_LIBDIR=${KOH_LIBDIR:-/gems/static-libs}
GI="gem install --no-document --install-dir /gems --platform ruby"
mkdir -p "$KOH_LIBDIR" /gems/.installed /out

prepare() {  # runs the app's koh.setup, and installs its koh.install lines once each
  [ ! -f koh.setup ] || sh koh.setup || return 1
  [ -f koh.install ] || return 0
  while read -r line; do
    case "$line" in ''|\#*) continue ;; esac
    stamp=/gems/.installed/$(printf '%s' "$line" | cksum | cut -d' ' -f1)
    [ -f "$stamp" ] && continue
    # shellcheck disable=SC2086
    $GI $line || return 1
    : > "$stamp"
  done < koh.install
}

for app in /apps/*/; do
  name=$(basename "$app")
  [ -f "$app/koh.gems" ] || continue
  case " ${ONLY:-$name} " in *" $name "*) ;; *) continue ;; esac
  log=/out/$name.build.log
  if ( cd "$app" && prepare ) > "$log" 2>&1 && APPS=$name sh /spike/build.sh >> "$log" 2>&1; then
    echo "built $name"
  else
    echo "BUILD FAILED $name"; tail -15 "$log"
  fi
done

# A prebuilt runtime: the database of one app on the runtime linked for another, with no compiler
# involved. hello's runtime carries every extension in Ruby and no gem's.
on_hello() {  # <app> <output>
  [ -f /w/hello.runtime ] && [ -f "/w/$1.db" ] || return 0
  cat /w/hello.runtime "/w/$1.db" > "/out/$2"
  ruby -e 'print [File.size(ARGV[0])].pack("Q<"), "CRATEDB1"' "/w/$1.db" >> "/out/$2"
  chmod +x "/out/$2"
}
on_hello cli cli-prebuilt
on_hello stdlib stdlib-prebuilt
on_hello json-gem json-gem-prebuilt
on_hello cext cext-prebuilt
