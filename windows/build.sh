#!/bin/bash
# Native Windows build of the spike, run in an MSYS2 CLANGARM64 shell, after ./build-ruby.sh.
# Binaries go to $KOH_WORK/out. Takes KOH_TRIM and KOH_Z as ../spike/build.sh does, and APPS.
#
# What differs from ../spike/build.sh:
# - The wrapped functions are kernel32 imports rather than libc, see cvfs.c.
# - The database goes in a PE section, as data after the image can't be signed cleanly.
HERE=$(cd "$(dirname "$0")" && pwd -W); S=$HERE/../spike; A=$HERE/../examples/pact_broker
M=$(cygpath -m "${KOH_WORK:-$HOME/koh}"); RB=$M/ruby-4.0.9
export KOH_TRIM=${KOH_TRIM-1} KOH_Z=${KOH_Z-1}
unset GEM_HOME GEM_PATH RUBYOPT RUBYLIB
export PATH=$(cygpath -u "$M")/ruby/bin:$PATH
set -e
W=$M/w; mkdir -p $W $M/out
gem() { ruby $RB/bin/gem "$@"; }
GI="install --no-document --install-dir $M/gems --platform ruby"
# System libxml2 and libxslt, as nokogiri's own build of them expects a Unix toolchain here.
[ -d $M/gems/gems/sqlite3-2.10.2 ] || gem $GI sqlite3 -v 2.10.2 -- --enable-system-libraries
[ -d $M/gems/gems/pact_broker-client-1.78.0 ] || gem $GI pact_broker-client:1.78.0
ls -d $M/gems/gems/nokogiri-* >/dev/null 2>&1 || gem $GI --force nokogiri -- --use-system-libraries
[ -d $M/gems/gems/pact_broker-2.122.0 ] || gem $GI puma pact_broker:2.122.0
[ -d $M/gems/gems/padrino-core-0.16.0.pre4 ] || gem $GI padrino-core -v 0.16.0.pre4
sed -e "s#/spike/boot.rb#$S/boot.rb#" -e 's#(o|a|so|c|h|cc|cpp|gemspec)#(o|a|so|dll|exe|lib|def|c|h|cc|cpp|gemspec)#' $S/pack.rb > $W/pack.rb
cp $S/closure.rb $W/closure.rb
cd $RB
ARCH=$(ruby -e 'print RbConfig::CONFIG["arch"]')
INC="-I$RB -I$RB/include -I$RB/.ext/include/$ARCH -I$W"  # not include/ruby: its io.h would shadow the CRT's
WRAPS=""
for f in CreateFileW CloseHandle GetFileType GetFileInformationByHandle GetFileInformationByHandleEx GetFinalPathNameByHandleW \
  DeviceIoControl GetFileAttributesW GetFileAttributesExW FindFirstFileW FindNextFileW FindClose GetFullPathNameW GetCurrentDirectoryW _wchdir _wopen; do
  WRAPS="$WRAPS -Wl,--wrap=__imp_$f"
done
WRAPS="$WRAPS -Wl,--wrap=_wchdir -Wl,--wrap=_wopen"
# Without these the headers say dllimport, and lld won't pull such a symbol out of a static library.
STATIC_DEFS="-DLIBXML_STATIC -DLIBXSLT_STATIC -DLIBEXSLT_STATIC -DYAML_DECLARE_STATIC"
clang -O2 -Wall -c $HERE/cvfs.c -o $W/cvfs.o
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
  for g in $(ruby $S/closure.rb $M/gems $(cat $app/koh.gems) | tr -d '\r'); do  # Ruby's puts writes CRLF here
    [ -d $M/gems/gems/$g/ext ] || continue
    for conf in $(find $M/gems/gems/$g/ext -name extconf.rb | grep -vE '/ext/.*/(ports|tmp)/'); do
      d=$(dirname $conf)
      [ -f $d/Makefile ] || ( cd $d && ruby extconf.rb >/dev/null )
      T=$(sed -n 's/^TARGET = //p' $d/Makefile); P=$(sed -n 's#^target_prefix = /\{0,1\}##p' $d/Makefile)
      [ -n "$T" ] || { echo "no native code on Windows: $g"; continue; }  # nio4r has a pure Ruby engine and a dummy Makefile
      if [ "$T" = prism ]; then echo "stdlib keeps: $g"; echo "$g" >> $W/$name.skip; continue; fi
      drop_stdlib_ext "${P:+$P/}$T"
      LIB=$(echo "${P:+$P/}$T" | tr / _)
      ( cd $d && make -j8 ARCH_FLAG="$STATIC_DEFS" >$W/make.log 2>&1 ) || { tail -30 $W/make.log; echo "make failed: $d"; exit 1; }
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
  echo "gem libs:$GEMLIBS"
  printf '%s\nextern void ruby_init_ext(const char *, void (*)(void));\nstatic void crate_register_static_exts(void){%s}\n' "$DECL" "$REG" > $W/static_exts.h
  clang -O2 $INC -c $W/extinit.c -o $W/extinit.o
  clang -O2 $INC -c $HERE/stub.c -o $W/stub.o
  ruby $W/pack.rb $W/$name.db $M/gems $app $W/$name.skip
  printf '.section .kohdb,"dr"\n.globl koh_db\n.globl koh_db_end\nkoh_db:\n.incbin "%s"\nkoh_db_end:\n' "$W/$name.db" > $W/db.S
  clang -c $W/db.S -o $W/db.o
  clang -O2 -static -fuse-ld=lld $WRAPS -Wl,--gc-sections -s -o $M/out/$name.exe \
    $W/cvfs.o $W/extinit.o $W/stub.o $W/db.o $ALLA $EXTA $GEMLIBS enc/encinit.o enc/libenc.a enc/libtrans.a libaarch64-ucrt-ruby400-static.a \
    -lssl -lcrypto -lyaml -lz -lsqlite3 -lffi -lgmp -liconv -llzma $(ruby -e 'print RbConfig::CONFIG["LIBS"]') -lcrypt32 -lws2_32 -luser32 -ladvapi32 -lm
  ls -la $M/out/$name.exe; ldd $M/out/$name.exe
}
for a in ${APPS:-client broker}; do build_app $a; done
