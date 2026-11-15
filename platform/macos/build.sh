#!/bin/sh
# Native macOS build: run build-ruby.sh or ../native-layers.sh ensure first. Binaries go to $KOH_WORK/out.
#
# What differs from ../linux/build.sh:
# - ld64 has no --wrap, so runtime/vfs.c defines libc's own symbols and finds the real ones with dlsym.
# - The database goes in a Mach-O section. Data appended after __LINKEDIT breaks the signature,
#   and arm64 won't run a binary with a bad one.
# - The result is signed, ad hoc. A download that Gatekeeper quarantines needs a Developer ID
#   signature and notarization instead.
# - ld64 rescans archives, so the link needs no --start-group.
# - The dlopen table (see runtime/cdl.c) reaches only the gems: they are merged with it in one object
#   that hides it, as ld64 has no --wrap and the VFS needs the real dlsym.
#
# Takes KOH_TRIM, KOH_Z, KOH_CA and KOH_DEBUG as ../linux/build.sh does, and APPS, default "client broker pactffi", from
# KOH_APPS, default examples/pact_broker.
#
# KOH_RUNTIME_ONLY=1 links a section of zeros instead of a packed app, for lib/kohakutou/macho.rb to replace. See
# build-runtime.sh.
K=$(cd "$(dirname "$0")/../.." && pwd); A=${KOH_APPS:-$K/examples/pact_broker}; PACK="ruby $K/exe/koh"
. "$K/platform/macos/env.sh"; . "$K/platform/shadow-exts.sh"; D=$M/deps; RB=$M/ruby-$V
PACK_OPTS="--skip-ext bundle,dylib"
[ "${KOH_TRIM-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --trim"
[ "${KOH_Z-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --compress"
[ "${KOH_CA-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --ca-file /etc/ssl/cert.pem"
[ "${KOH_DEBUG-0}" != 1 ] || PACK_OPTS="$PACK_OPTS --debug"
export PATH=$M/ruby/bin:$D/bin:$PATH PKG_CONFIG_LIBDIR=/nonexistent
set -e
[ "$(ruby -e 'print RUBY_VERSION')" = "$V" ] || { echo "$M/ruby isn't Ruby $V, so run build-ruby.sh or use another KOH_WORK"; exit 1; }
W=$M/w; L=$M/static-libs; mkdir -p $W
sh $K/platform/macos/install-gems.sh
cd $RB; mkdir -p $M/out
RUBYARCH=$(ruby -e 'print RbConfig::CONFIG["arch"]')
INC="-I$RB -I$RB/include -I$RB/.ext/include/$RUBYARCH -I$RB/include/ruby -I$D/include -I$W"
$CLANG -arch $ARCH -O2 -Wall -c $K/runtime/vfs.c -o $W/vfs.o -I$D/include
nm -gU $W/vfs.o | sed -n 's/.* T _\([^$]*\).*/\1/p' | LC_ALL=C sort -u > $W/vfs.names
drop_stdlib_ext() {
  sym=$(sed -n "s#.*init(\(Init_[A-Za-z0-9_]*\), \"$1\").*#\1#p" $W/extinit.c)
  [ -n "$sym" ] || return 0
  sed -i '' "/init($sym, /d" $W/extinit.c
  for a in $ALLA; do if nm -g $a 2>/dev/null | grep -q " T _$sym\$"; then ALLA=$(echo " $ALLA " | sed "s# $a # #"); fi; done
  echo "gem replaces stdlib: $1"
}
# A binary that would break on the macOS it claims to support fails here, on this newer machine, rather than for a user.
# - ld only warns about an object built for a newer macOS. A prebuilt library's objects carry the target its authors chose,
#   which this build can't change, so those are named and let through, and that binary doesn't reach back as far.
# - A function newer than the target is imported weakly, and a caller that doesn't check jumps to null.
# - Every library has to be on every Mac, and liblzma is only here if a gem added it again.
check_target() {
  OLD=$(grep 'built for newer' $W/$1.link.log | grep -v "$L/" || true)
  [ -z "$OLD" ] || { echo "$OLD"; echo "$1 links objects newer than macOS $MACOSX_DEPLOYMENT_TARGET. If $M has an older build, delete it and start again."; exit 1; }
  PRE=$(grep 'built for newer' $W/$1.link.log | grep -c "$L/" || true)
  [ "$PRE" = 0 ] || echo "note: $1 has $PRE prebuilt objects that declare a macOS newer than $MACOSX_DEPLOYMENT_TARGET"
  [ "$(vtool -show-build $M/out/$1 | awk '$1 == "minos" { print $2 }')" = "$MACOSX_DEPLOYMENT_TARGET" ] || { vtool -show-build $M/out/$1; echo "$1 isn't marked for macOS $MACOSX_DEPLOYMENT_TARGET"; exit 1; }
  WEAK=$(nm -um $M/out/$1 | grep '(undefined) weak external' || true)
  [ -z "$WEAK" ] || { echo "$WEAK"; echo "$1 imports these weakly, so they may be null on macOS $MACOSX_DEPLOYMENT_TARGET. See build-ruby.sh."; exit 1; }
  FOREIGN=$(otool -L $M/out/$1 | tail -n +2 | awk '{print $1}' | grep -E -v '^(/usr/lib/|/System/Library/)' || true; otool -L $M/out/$1 | grep lzma || true)
  [ -z "$FOREIGN" ] || { echo "$FOREIGN"; echo "$1 links libraries that aren't on every Mac"; exit 1; }
}
# Adds a library once. -lX becomes $KOH_LIBDIR/libX.a when that exists, so a dylib of the same name can't win.
add_lib() {
  t=$1
  case "$t" in -l*) [ ! -f "$KOH_LIBDIR/lib${t#-l}.a" ] || t=$KOH_LIBDIR/lib${t#-l}.a ;; esac
  case " $GEMLIBS " in *" $t "*) ;; *) GEMLIBS="$GEMLIBS $t" ;; esac
}
build_app() {
  name=$1; app=$A/$1; EXTA=""; REG=""; DECL=""; GEMLIBS=""; : > $W/$name.skip
  cp ext/extinit.c $W/extinit.c
  ALLA=$(find ext -name '*.a' | sort | tr '\n' ' ')
  for g in $($PACK closure $M/gems $(cat $app/koh.gems)); do
    [ -d $M/gems/gems/$g/ext ] || continue
    for conf in $(find $M/gems/gems/$g/ext -name extconf.rb | grep -vE '/ext/.*/(ports|tmp)/' | LC_ALL=C sort); do
      d=$(dirname $conf)
      [ -f $d/Makefile ] || ( cd $d && ruby extconf.rb >/dev/null )
      T=$(sed -n 's/^TARGET = //p' $d/Makefile); P=$(sed -n 's#^target_prefix = /\{0,1\}##p' $d/Makefile)
      # The VFS links libsqlite3; a gem vendoring its own would put a second copy, and second symbols, in the binary.
      if [ "$T" = sqlite3_native ] && ! grep -q '^LIBS = .*-lsqlite3' $d/Makefile; then
        echo "$g builds its own SQLite. Install it with -- --enable-system-libraries so it shares the runtime's."; exit 1
      fi
      if [ "$T" = prism ]; then echo "stdlib keeps: $g"; echo "$g" >> $W/$name.skip; continue; fi
      drop_stdlib_ext "${P:+$P/}$T"
      LIB=$(echo "${P:+$P/}$T" | tr / _)
      ( cd $d && make -j8 >$W/make.log 2>&1 ) || { tail -30 $W/make.log; echo "make failed: $d"; exit 1; }
      ( cd $d && rm -f $W/gem_$LIB.a && ar rcs $W/gem_$LIB.a $(sed -n 's/^OBJS = //p' Makefile) )
      EXTA="$EXTA $W/gem_$LIB.a"
      for tok in $(sed -n 's/^LIBS = //p' $d/Makefile); do
        # nokogiri adds this whenever the SDK has it, though its libxml2 is built without lzma and never calls it.
        [ "$tok" != -llzma ] || continue
        case "$tok" in *.a|-l*) add_lib "$tok" ;; esac
      done
      F=$T.so; [ -n "$P" ] && F=$P/$T.so
      DECL="$DECL void Init_$T(void);"; REG="$REG ruby_init_ext(\"$F\", Init_$T);"
      echo "static ext: $F"
    done
  done
  # A static library's own dependencies aren't in the gem's Makefile, so an app lists them in koh.libs, as on Linux.
  libs=$app/koh.libs.macos; [ -f $libs ] || libs=$app/koh.libs
  if [ -f $libs ]; then for tok in $(eval echo "$(grep -v '^#' $libs)"); do add_lib "$tok"; done; fi

  echo "gem libs:$GEMLIBS"
  printf '%s\nextern void ruby_init_ext(const char *, void (*)(void));\nstatic void koh_register_static_exts(void){%s}\n' "$DECL" "$REG" > $W/static_exts.h
  shadow_exts "$PACK" $W $name macos $app $M/gems "$RB"
  $CLANG -arch $ARCH -O2 $INC -c $W/extinit.c -o $W/extinit.o
  $CLANG -arch $ARCH -O2 $INC -c $K/runtime/stub.c -o $W/stub.o
  DLLIBS=""; : > $W/$name.link.log
  if [ -f $app/koh.static ]; then
    $PACK dltable $W/$name.dltable.c $L nm < $app/koh.static
    $CLANG -arch $ARCH -O2 -Wall -c $K/runtime/cdl.c -o $W/cdl.o
    $CLANG -arch $ARCH -O2 -w -c $W/$name.dltable.c -o $W/$name.dltable.o
    GEMS=""; for a in $EXTA; do GEMS="$GEMS -force_load $a"; done
    ld -r -arch $ARCH -platform_version macos $MACOSX_DEPLOYMENT_TARGET $SDK_VERSION -o $W/$name.gems.o $W/cdl.o $W/$name.dltable.o $GEMS \
      -unexported_symbol _dlopen -unexported_symbol _dlsym -unexported_symbol _dlerror -unexported_symbol _dlclose 2>> $W/$name.link.log
    EXTA=$W/$name.gems.o
    # Only the exported names stay visible, as a library can bundle a dependency Ruby also defines.
    sed s/^/_/ $W/$name.dltable.c.syms > $W/$name.exports
    ld -r -arch $ARCH -platform_version macos $MACOSX_DEPLOYMENT_TARGET $SDK_VERSION -o $W/$name.static.o -exported_symbols_list $W/$name.exports \
      $(sed "s/^/-u /" $W/$name.exports) $(awk "!/^#/ {print \"$L/lib\" \$1 \".a\"}" $app/koh.static) 2>> $W/$name.link.log
    # What a Rust static library expects of the system.
    DLLIBS="$W/$name.static.o -liconv -lc++ -framework Security -framework SystemConfiguration -framework IOKit"
  fi
  if [ "${KOH_RUNTIME_ONLY-0}" = 1 ]; then
    ruby -r zlib -e 'd = "\0" * 16384; crc = Zlib.crc32(d[0, 68]); crc = Zlib.crc32(d[72, 16384 - 72], crc); d[68, 4] = [crc].pack("N"); File.binwrite(ARGV[0], d)' "$W/$name.db"
  else
    $PACK pack --gems $M/gems --app $app --out $W/$name.db --skip-file $W/$name.skip $PACK_OPTS
    [ ! -f $app/koh.dbsql ] || sqlite3 $W/$name.db < $app/koh.dbsql  # a test changing what's packed
  fi
  $CLANG -arch $ARCH -O2 -L$D/lib -Wl,-dead_strip -Wl,-sectcreate,__KOH,__db,$W/$name.db -Wl,-map,$W/$name.map -o $M/out/$name \
    $W/vfs.o $W/extinit.o $W/stub.o $ALLA $EXTA $GEMLIBS $DLLIBS enc/encinit.o enc/libenc.a enc/libtrans.a $(ruby -e 'print RbConfig::CONFIG["LIBRUBY_A"]') \
    -lssl -lcrypto -lyaml -lz -lsqlite3 $(ruby -e 'print RbConfig::CONFIG["LIBS"]') -lm -lpthread -ldl -lobjc -framework CoreFoundation 2>> $W/$name.link.log \
    || { cat $W/$name.link.log; exit 1; }
  cat $W/$name.link.log
  check_target $name
  # A caller of name$SUFFIX goes past a VFS that only defines plain name, and nothing else would fail until a path was missed.
  MISSED=$(nm -u $M/out/$name | sed -n 's/^_\([^$]*\)\$.*/\1/p' | LC_ALL=C sort -u | comm -12 - $W/vfs.names)
  [ -z "$MISSED" ] || { echo "$name calls variants of these that runtime/vfs.c doesn't define:" $MISSED; exit 1; }
  # These walk directories inside libSystem, through its own opendir, where /__koh__ doesn't exist.
  WALKERS=$(nm -u $M/out/$name | sed -En 's/^_(glob|fts_open|nftw|ftw)(\$.*)?$/\1/p' | LC_ALL=C sort -u)
  [ -z "$WALKERS" ] || { echo "$name calls libSystem directory walkers that can't see the VFS:" $WALKERS; exit 1; }
  strip -x $M/out/$name 2>/dev/null || true
  codesign --force -s - $M/out/$name
  ls -la $M/out/$name; otool -L $M/out/$name
}
for a in ${APPS:-client broker pactffi}; do build_app $a; done
