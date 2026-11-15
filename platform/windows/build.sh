#!/bin/bash
# Windows build, run in an MSYS2 CLANGARM64 shell for KOH_ARCH (see env.sh), after ./build-ruby.sh or ../native-layers.sh ensure.
# Binaries go to $KOH_WORK/out. Takes KOH_TRIM, KOH_Z, KOH_CA and KOH_DEBUG as ../linux/build.sh does, and APPS, default "client broker pactffi".
#
# What differs from ../linux/build.sh:
# - The wrapped functions are kernel32 imports rather than libc, see vfs.c.
# - The database goes in a PE section, as data after the image can't be signed cleanly: see lib/kohakutou/pe.rb.
#
# KOH_RUNTIME_ONLY=1 links with no database, for that to add to. See build-runtime.sh.
HERE=$(cd "$(dirname "$0")" && pwd -W); K=$(cd "$HERE/../.." && pwd -W); A=$(cygpath -m "${KOH_APPS:-$K/examples/pact_broker}"); PACK="ruby $K/exe/koh"
M=$(cygpath -m "${KOH_WORK:-$HOME/koh}")
PACK_OPTS="--skip-ext dll,exe,lib,def"
[ "${KOH_TRIM-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --trim"
[ "${KOH_Z-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --compress"
[ "${KOH_CA-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --ca-file $(cygpath -m $MINGW_PREFIX/etc/ssl/cert.pem)"
[ "${KOH_DEBUG-0}" != 1 ] || PACK_OPTS="$PACK_OPTS --debug"
unset GEM_HOME GEM_PATH RUBYOPT RUBYLIB
# A runner may point these at a file only its own shell can see; this MSYS2 has its own /tmp and its own CA bundle.
unset SSL_CERT_FILE CURL_CA_BUNDLE
. "$(cygpath -u "$HERE")/env.sh"
. "$(cygpath -u "$K")/platform/shadow-exts.sh"
export PATH=$(cygpath -u "$M")/ruby/bin:$KOH_PATH:/usr/bin:$PATH
set -e
set -x
echo 'ruby eval test:'; ruby -e 'puts :ok' || true
RB=$(ls -d "$M"/ruby-* | head -1)
LIBRUBY=$(ruby -r rbconfig -e 'print RbConfig::CONFIG["LIBRUBY_A"]')
echo "ruby interpreter:"; command -v ruby || true; ruby -v || true
echo "ruby dependencies:"
cygcheck "$M/ruby/bin/ruby.exe" 2>&1 | head -40 || true
echo "mingw bin on PATH:"
command -v $CC || true
W=$M/w; L=$M/static-libs; mkdir -p $W $M/out
bash $HERE/install-gems.sh
cd $RB
ARCH=$(ruby -r rbconfig -e 'print RbConfig::CONFIG["arch"]')
INC="-I$RB -I$RB/include -I$RB/.ext/include/$ARCH -I$W"  # not include/ruby: its io.h would shadow the CRT's
# Without these the headers say dllimport, and lld won't pull such a symbol out of a static library.
STATIC_DEFS="-DLIBXML_STATIC -DLIBXSLT_STATIC -DLIBEXSLT_STATIC -DYAML_DECLARE_STATIC"
$CC -O2 -Wall -c $HERE/vfs.c -o $W/vfs.o
# Every __wrap_ that vfs.c defines, as on Linux, so a new wrapper can't be left out of the link.
WRAPS=$(llvm-nm -g $W/vfs.o | sed -n 's/.* [TD] __wrap_\(.*\)/-Wl,--wrap=\1/p' | LC_ALL=C sort | tr '\n' ' ')
[ -n "$WRAPS" ] || { echo "vfs.o defines no wrappers"; exit 1; }
drop_stdlib_ext() {
  sym=$(sed -n "s#.*init(\(Init_[A-Za-z0-9_]*\), \"$1\").*#\1#p" $W/extinit.c)
  [ -n "$sym" ] || return 0
  sed -i "/init($sym, /d" $W/extinit.c
  for a in $ALLA; do if llvm-nm -g $a 2>/dev/null | grep -q " T $sym\$"; then ALLA=$(echo " $ALLA " | sed "s# $a # #"); fi; done
  echo "gem replaces stdlib: $1"
}
build_app() {
  name=$1; app=$A/$1; EXTA=""; REG=""; DECL=""; GEMLIBS=""; : > $W/$name.skip
  cp ext/extinit.c $W/extinit.c
  ALLA=$(find ext -name '*.a' | sort | tr '\n' ' ')
  for g in $($PACK closure $M/gems $(cat $app/koh.gems) | tr -d '\r'); do  # Ruby's puts writes CRLF here
    [ -d $M/gems/gems/$g/ext ] || continue
    for conf in $(find $M/gems/gems/$g/ext -name extconf.rb | grep -vE '/ext/.*/(ports|tmp)/' | LC_ALL=C sort); do
      d=$(dirname $conf)
      if [ ! -f "$d/Makefile" ]; then echo "extconf $g $conf"; ( cd "$d" && ruby extconf.rb ) || { echo "extconf failed: $d"; exit 1; }; fi
      T=$(sed -n 's/^TARGET = //p' $d/Makefile); P=$(sed -n 's#^target_prefix = /\{0,1\}##p' $d/Makefile)
      # The VFS links libsqlite3; a gem vendoring its own would put a second copy, and second symbols, in the binary.
      if [ "$T" = sqlite3_native ] && ! grep -q '^LIBS = .*-lsqlite3' $d/Makefile; then
        echo "$g builds its own SQLite. Install it with -- --enable-system-libraries so it shares the runtime's."; exit 1
      fi
      [ -n "$T" ] || { echo "no native code on Windows: $g"; continue; }  # nio4r has a pure Ruby engine and a dummy Makefile
      if [ "$T" = prism ]; then echo "stdlib keeps: $g"; echo "$g" >> $W/$name.skip; continue; fi
      drop_stdlib_ext "${P:+$P/}$T"
      LIB=$(echo "${P:+$P/}$T" | tr / _)
      ( cd $d && make -j"$(nproc 2>/dev/null || echo 4)" ARCH_FLAG="$STATIC_DEFS" >$W/make.log 2>&1 ) || { tail -30 $W/make.log; echo "make failed: $d"; exit 1; }
      ( cd $d && rm -f $W/gem_$LIB.a && llvm-ar rcs $W/gem_$LIB.a $(sed -n 's/^OBJS = //p' Makefile) )
      EXTA="$EXTA $W/gem_$LIB.a"
      for tok in $(sed -n 's/^LIBS = //p' $d/Makefile); do
        case "$tok" in '-l$('*|-llib*) ;; *.a|-l*) case " $GEMLIBS " in *" $tok "*) ;; *) GEMLIBS="$GEMLIBS $tok" ;; esac ;; esac
      done
      F=$T.so; [ -n "$P" ] && F=$P/$T.so
      DECL="$DECL void Init_$T(void);"; REG="$REG ruby_init_ext(\"$F\", Init_$T);"
      echo "static ext: $F"
    done
  done
  # A static library's own dependencies aren't in the gem's Makefile, so an app lists them in koh.libs.windows or koh.libs.
  libs=$app/koh.libs.windows; [ -f $libs ] || libs=$app/koh.libs
  [ ! -f $libs ] || GEMLIBS="$GEMLIBS $(eval echo "$(tr -d '\r' < $libs | grep -v '^#')")"

  echo "gem libs:$GEMLIBS"
  printf '%s\nextern void ruby_init_ext(const char *, void (*)(void));\nstatic void koh_register_static_exts(void){%s}\n' "$DECL" "$REG" > $W/static_exts.h
  shadow_exts "$PACK" $W $name windows $app $M/gems "$RB"
  $CC -O2 $INC -c $W/extinit.c -o $W/extinit.o
  $CC -O2 $INC -c $HERE/stub.c -o $W/stub.o
  DLOBJ=""; DLWRAP=""; DLLIBS=""; RENAMED=""
  if [ -f $app/koh.static ]; then
    $PACK dltable $W/$name.dltable.c $L llvm-nm < $app/koh.static
    tr -d "\r" < $W/$name.dltable.c.syms > $W/$name.syms
    $CC -O2 -Wall -c $K/runtime/cdl.c -o $W/cdl.o
    $CC -O2 -w -c $W/$name.dltable.c -o $W/$name.dltable.o
    $CC -O2 -Wall -c $HERE/msvcshim.c -o $W/msvcshim.o
    DLOBJ="$W/cdl.o $W/msvcshim.o $W/$name.dltable.o"
    DLWRAP="-Wl,--wrap=__imp_LoadLibraryExA -Wl,--wrap=__imp_GetProcAddress -Wl,--wrap=__imp_FreeLibrary"
    # A library can bundle a dependency Ruby also defines. lld has no relocatable link to hide it with,
    # and llvm-objcopy rejects these MSVC archives, so whatever both define is renamed on Ruby's side.
    OURS="$ALLA $EXTA enc/libenc.a enc/libtrans.a enc/encinit.o $LIBRUBY"
    llvm-nm -gj --defined-only $OURS 2>/dev/null | sed "/^$/d" | LC_ALL=C sort -u > $W/$name.ours
    : > $W/$name.rename
    for l in $(awk "!/^#/ {print \$1}" $app/koh.static | tr -d "\r"); do
      lib=$L/$l.lib; [ -f "$lib" ] || lib=$L/lib$l.a
      llvm-nm -gj --defined-only "$lib" 2>/dev/null | sed "/^$/d" | LC_ALL=C sort -u | LC_ALL=C comm -12 - $W/$name.ours | sed "s/.*/& koh_ruby_&/" >> $W/$name.rename
      DLLIBS="$DLLIBS $lib"
    done
    echo "$(wc -l < $W/$name.rename) symbols renamed in Ruby"
    mkdir -p $W/rn; RENAMED=""
    for a in $OURS; do
      o=$W/rn/$(echo $a | tr /: __); llvm-objcopy --redefine-syms=$W/$name.rename $a $o; RENAMED="$RENAMED $o"
    done
    # An MSVC library asks for this by name. mingw-w64 calls the same aliases moldname.
    cp "$(cygpath -u "$($CC -print-file-name=libmoldname.a)")" $W/libOLDNAMES.a
    DLLIBS="-L$W $DLLIBS -lbcrypt -lntdll -luserenv -lsecur32 -lncrypt -lole32 -loleaut32 -liphlpapi -lshell32 -lpsapi -lpdh -lpowrprof -lnetapi32 -lsynchronization -lruntimeobject"
  fi
  $CC -O2 -static -fuse-ld=lld $WRAPS $DLWRAP -Wl,--gc-sections -s -o $W/$name.linked.exe \
    -L$KOH_DEPS_W/lib $W/vfs.o $DLOBJ $W/extinit.o $W/stub.o ${RENAMED:-$ALLA $EXTA enc/libenc.a enc/libtrans.a enc/encinit.o $LIBRUBY} -Wl,--start-group $GEMLIBS -Wl,--end-group $DLLIBS \
    -lssl -lcrypto -lyaml -lz -lsqlite3 -lffi -lgmp -liconv -llzma $(ruby -e 'print RbConfig::CONFIG["LIBS"]') -lcrypt32 -lws2_32 -luser32 -ladvapi32 -lm
  if [ "${KOH_RUNTIME_ONLY-0}" = 1 ]; then
    cp $W/$name.linked.exe $M/out/$name.exe
  else
    $PACK pack --gems $M/gems --app $app --out $W/$name.db --skip-file $W/$name.skip $PACK_OPTS
    if [ -f "$app/koh.dbsql" ]; then sqlite3 "$W/$name.db" < "$app/koh.dbsql"; fi
    $PACK join $W/$name.linked.exe $W/$name.db $M/out/$name.exe
  fi
  ls -la $M/out/$name.exe; ldd $M/out/$name.exe
}
for a in ${APPS:-client broker pactffi}; do build_app $a; done
