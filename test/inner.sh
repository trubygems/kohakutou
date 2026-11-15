#!/bin/sh
# Runs inside the Ruby image, driven by test/build.sh. Apps are in /apps/<name>, binaries go to /out.
# One app failing to build doesn't stop the others, as run.sh reports each one.
export PATH=/opt/ruby/bin:$PATH KOH_LIBDIR=${KOH_LIBDIR:-/gems/static-libs}
mkdir -p /out

for app in /apps/*/; do
  name=$(basename "$app")
  [ -f "$app/koh.gems" ] || continue
  case " ${ONLY:-$name} " in *" $name "*) ;; *) continue ;; esac
  log=/out/$name.build.log
  if ( cd "$app" && sh /test/prepare-app.sh ) > "$log" 2>&1 && APPS=$name sh /koh/platform/linux/build.sh >> "$log" 2>&1; then
    echo "built $name"
  else
    echo "BUILD FAILED $name"; tail -15 "$log"
  fi
done

# A prebuilt runtime: the database of one app on the runtime linked for another, with no compiler
# involved. hello's runtime carries every extension in Ruby and no gem's.
on_hello() {  # <app> <output>
  [ -f /w/hello.runtime ] && [ -f "/w/$1.db" ] || return 0
  ruby /koh/exe/koh join /w/hello.runtime "/w/$1.db" "/out/$2"
}
on_hello cli cli-prebuilt
on_hello stdlib stdlib-prebuilt
on_hello json-gem json-gem-prebuilt
on_hello cext cext-prebuilt

# The database writer against real SQLite, and the Mach-O rewriter, which no macOS is needed to check. run.sh reports them.
if [ -z "${ONLY:-}" ]; then
  mkdir -p /koh/test; cp /test/database_test.rb /test/macho_test.rb /test/pe_test.rb /test/app_test.rb /test/exts_test.rb /koh/test/
  ruby /koh/test/database_test.rb > /out/database.log 2>&1 && : > /out/database.passed
  ruby /koh/test/macho_test.rb > /out/macho.log 2>&1 && : > /out/macho.passed
  ruby /koh/test/pe_test.rb > /out/pe.log 2>&1 && : > /out/pe.passed
  ruby /koh/test/app_test.rb > /out/app.log 2>&1 && : > /out/app.passed
  ruby /koh/test/exts_test.rb > /out/exts.log 2>&1 && : > /out/exts.passed
fi
true
