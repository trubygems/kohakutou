#!/bin/sh
# Native macOS build of the spike: run build-ruby.sh first. Binaries go to $KOH_WORK/out.
#
# What differs from ../spike/build.sh:
# - ld64 has no --wrap, so cvfs.c defines libc's own symbols and finds the real ones with dlsym.
# - The database goes in a Mach-O section. Data appended after __LINKEDIT breaks the signature,
#   and arm64 won't run a binary with a bad one.
# - The result is signed, ad hoc. A download that Gatekeeper quarantines needs a Developer ID
#   signature and notarization instead.
# - ld64 rescans archives, so the link needs no --start-group.
# - The dlopen table (see ../spike/cdl.c) reaches only the gems: they are merged with it in one object
#   that hides it, as ld64 has no --wrap and the VFS needs the real dlsym.
#
# Takes KOH_TRIM and KOH_Z as ../spike/build.sh does, and APPS, default "client broker pactffi", from
# KOH_APPS, default ../examples/pact_broker.
HERE=$(cd "$(dirname "$0")" && pwd); S=$HERE/../spike; A=${KOH_APPS:-$HERE/../examples/pact_broker}
M=${KOH_WORK:-$HOME/.cache/kohakutou/macos}; D=$M/deps; RB=$M/ruby-4.0.9
export KOH_TRIM=${KOH_TRIM-1} KOH_Z=${KOH_Z-1}
[ "${KOH_CA-1}" = 1 ] && export KOH_CA_FILE=/etc/ssl/cert.pem
export PATH=$M/ruby/bin:/opt/homebrew/opt/sqlite/bin:$PATH MACOSX_DEPLOYMENT_TARGET=13.0 PKG_CONFIG_LIBDIR=/nonexistent
GI="gem install --no-document --install-dir $M/gems --platform ruby"
set -e
W=$M/w; mkdir -p $W
[ -d $M/gems/gems/sqlite3-2.10.2 ] || $GI sqlite3 -v 2.10.2 -- --enable-system-libraries --with-sqlite3-dir=$D
[ -d $M/gems/gems/pact_broker-client-1.78.0 ] || $GI pact_broker-client:1.78.0
ls $M/gems/gems/nokogiri-*/ports/*/libxml2/*/lib/libxml2.a >/dev/null 2>&1 || $GI --force nokogiri -- --disable-clean
[ -d $M/gems/gems/pact_broker-2.122.0 ] || $GI puma pact_broker:2.122.0
[ -d $M/gems/gems/padrino-core-0.16.0.pre4 ] || $GI padrino-core -v 0.16.0.pre4
# As in ../spike/go.sh, the gem for its Ruby and the static build of the same library version.
[ -d $M/gems/gems/ffi-1.17.4 ] || $GI ffi -v 1.17.4
[ -d $M/gems/gems/pact-ffi-0.5.8.1-$(uname -m)-darwin ] || gem install --no-document --install-dir $M/gems --ignore-dependencies --platform $(uname -m)-darwin pact-ffi -v 0.5.8.1
L=$M/static-libs; mkdir -p $L
if [ ! -f $L/libpact_ffi.a ]; then
  F=libpact_ffi-macos-$(uname -m | sed s/arm64/aarch64/).a.gz; U=https://github.com/pact-foundation/pact-reference/releases/download/libpact_ffi-v0.5.8/$F
  ( cd $L && curl -fsSL -O $U && curl -fsSL -O $U.sha256 && shasum -a 256 -c $F.sha256 && gunzip -c $F > libpact_ffi.a && rm $F $F.sha256 )
fi
# pack.rb is shared: it just needs to know where boot.rb is, and that a Mac extension is a .bundle.
sed -e "s#/spike/boot.rb#$S/boot.rb#" -e 's#(o|a|so|c|h|cc|cpp|gemspec)#(o|a|so|bundle|dylib|c|h|cc|cpp|gemspec)#' $S/pack.rb > $W/pack.rb
cp $S/closure.rb $W/closure.rb
cd $RB; mkdir -p $M/out
ARCH=$(ruby -e 'print RbConfig::CONFIG["arch"]')
INC="-I$RB -I$RB/include -I$RB/.ext/include/$ARCH -I$RB/include/ruby -I$D/include -I$W"
clang -O2 -Wall -c $HERE/cvfs.c -o $W/cvfs.o -I$D/include
drop_stdlib_ext() {
  sym=$(sed -n "s#.*init(\(Init_[A-Za-z0-9_]*\), \"$1\").*#\1#p" $W/extinit.c)
  [ -n "$sym" ] || return 0
  sed -i '' "/init($sym, /d" $W/extinit.c
  for a in $ALLA; do if nm -g $a 2>/dev/null | grep -q " T _$sym\$"; then ALLA=$(echo " $ALLA " | sed "s# $a # #"); fi; done
  echo "gem replaces stdlib: $1"
}
build_app() {
  name=$1; app=$A/$1; EXTA=""; REG=""; DECL=""; GEMLIBS=""; : > $W/$name.skip
  cp ext/extinit.c $W/extinit.c
  ALLA=$(find ext -name '*.a' | sort | tr '\n' ' ')
  for g in $(ruby $S/closure.rb $M/gems $(cat $app/koh.gems)); do
    [ -d $M/gems/gems/$g/ext ] || continue
    for conf in $(find $M/gems/gems/$g/ext -name extconf.rb | grep -vE '/ext/.*/(ports|tmp)/'); do
      d=$(dirname $conf)
      [ -f $d/Makefile ] || ( cd $d && ruby extconf.rb >/dev/null )
      T=$(sed -n 's/^TARGET = //p' $d/Makefile); P=$(sed -n 's#^target_prefix = /\{0,1\}##p' $d/Makefile)
      if [ "$T" = prism ]; then echo "stdlib keeps: $g"; echo "$g" >> $W/$name.skip; continue; fi
      drop_stdlib_ext "${P:+$P/}$T"
      LIB=$(echo "${P:+$P/}$T" | tr / _)
      ( cd $d && make -j8 >$W/make.log 2>&1 ) || { tail -30 $W/make.log; echo "make failed: $d"; exit 1; }
      ( cd $d && rm -f $W/gem_$LIB.a && ar rcs $W/gem_$LIB.a $(sed -n 's/^OBJS = //p' Makefile) )
      EXTA="$EXTA $W/gem_$LIB.a"
      for tok in $(sed -n 's/^LIBS = //p' $d/Makefile); do
        case "$tok" in *.a|-l*) case " $GEMLIBS " in *" $tok "*) ;; *) GEMLIBS="$GEMLIBS $tok" ;; esac ;; esac
      done
      F=$T.so; [ -n "$P" ] && F=$P/$T.so
      DECL="$DECL void Init_$T(void);"; REG="$REG ruby_init_ext(\"$F\", Init_$T);"
      echo "static ext: $F"
    done
  done
  echo "gem libs:$GEMLIBS"
  printf '%s\nextern void ruby_init_ext(const char *, void (*)(void));\nstatic void crate_register_static_exts(void){%s}\n' "$DECL" "$REG" > $W/static_exts.h
  clang -O2 $INC -c $W/extinit.c -o $W/extinit.o
  clang -O2 $INC -c $HERE/stub.c -o $W/stub.o
  DLLIBS=""
  if [ -f $app/koh.static ]; then
    ruby $S/dltable.rb $W/$name.dltable.c $L nm < $app/koh.static
    clang -O2 -Wall -c $S/cdl.c -o $W/cdl.o
    clang -O2 -w -c $W/$name.dltable.c -o $W/$name.dltable.o
    GEMS=""; for a in $EXTA; do GEMS="$GEMS -force_load $a"; done
    ld -r -arch $(uname -m) -platform_version macos $MACOSX_DEPLOYMENT_TARGET $(xcrun --show-sdk-version) -o $W/$name.gems.o $W/cdl.o $W/$name.dltable.o $GEMS \
      -unexported_symbol _dlopen -unexported_symbol _dlsym -unexported_symbol _dlerror -unexported_symbol _dlclose
    EXTA=$W/$name.gems.o
    # Only the exported names stay visible, as a library can bundle a dependency Ruby also defines.
    sed s/^/_/ $W/$name.dltable.c.syms > $W/$name.exports
    ld -r -arch $(uname -m) -platform_version macos $MACOSX_DEPLOYMENT_TARGET $(xcrun --show-sdk-version) -o $W/$name.static.o -exported_symbols_list $W/$name.exports \
      $(sed "s/^/-u /" $W/$name.exports) $(awk "!/^#/ {print \"$L/lib\" \$1 \".a\"}" $app/koh.static)
    # What a Rust static library expects of the system.
    DLLIBS="$W/$name.static.o -liconv -lc++ -framework Security -framework SystemConfiguration -framework IOKit"
  fi
  ruby $W/pack.rb $W/$name.db $M/gems $app $W/$name.skip
  clang -O2 -L$D/lib -Wl,-dead_strip -Wl,-sectcreate,__KOH,__db,$W/$name.db -Wl,-map,$W/$name.map -o $M/out/$name \
    $W/cvfs.o $W/extinit.o $W/stub.o $ALLA $EXTA $GEMLIBS $DLLIBS enc/encinit.o enc/libenc.a enc/libtrans.a libruby.4.0-static.a \
    -lssl -lcrypto -lyaml -lz -lsqlite3 $(ruby -e 'print RbConfig::CONFIG["LIBS"]') -lm -lpthread -ldl -lobjc -framework CoreFoundation
  strip -x $M/out/$name 2>/dev/null || true
  codesign --force -s - $M/out/$name
  ls -la $M/out/$name; otool -L $M/out/$name
}
for a in ${APPS:-client broker pactffi}; do build_app $a; done
