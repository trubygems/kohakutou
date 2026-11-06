#!/bin/bash
# Native Windows build, run in an MSYS2 CLANGARM64 shell, after ./build-ruby.sh.
# Binaries go to $KOH_WORK/out. Takes KOH_TRIM, KOH_Z, KOH_CA and KOH_DEBUG as ../linux/build.sh does, and APPS, default "client broker pactffi".
#
# What differs from ../linux/build.sh:
# - The wrapped functions are kernel32 imports rather than libc, see vfs.c.
# - The database goes in a PE section, as data after the image can't be signed cleanly.
HERE=$(cd "$(dirname "$0")" && pwd -W); K=$(cd "$HERE/../.." && pwd -W); A=$K/examples/pact_broker; PACK="ruby $K/bin/koh-pack"
M=$(cygpath -m "${KOH_WORK:-$HOME/koh}")
PACK_OPTS="--skip-ext dll,exe,lib,def"
[ "${KOH_TRIM-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --trim"
[ "${KOH_Z-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --compress"
[ "${KOH_CA-1}" != 1 ] || PACK_OPTS="$PACK_OPTS --ca-file $(cygpath -m $MINGW_PREFIX/etc/ssl/cert.pem)"
[ "${KOH_DEBUG-0}" != 1 ] || PACK_OPTS="$PACK_OPTS --debug"
unset GEM_HOME GEM_PATH RUBYOPT RUBYLIB
# A runner may point these at a file only its own shell can see; this MSYS2 has its own /tmp and its own CA bundle.
unset SSL_CERT_FILE CURL_CA_BUNDLE
export PATH=$(cygpath -u "$M")/ruby/bin:$PATH
set -e
RB=$M/ruby-$(ruby -e 'print RUBY_VERSION'); LIBRUBY=$(ruby -e 'print RbConfig::CONFIG["LIBRUBY_A"]')
W=$M/w; mkdir -p $W $M/out
gem() { ruby $RB/bin/gem "$@"; }
GI="install --no-document --install-dir $M/gems --platform ruby"
# System libxml2 and libxslt, as nokogiri's own build of them expects a Unix toolchain here.
[ -d $M/gems/gems/sqlite3-2.10.2 ] || gem $GI sqlite3 -v 2.10.2 -- --enable-system-libraries
[ -d $M/gems/gems/pact_broker-client-1.78.0 ] || gem $GI pact_broker-client:1.78.0
ls -d $M/gems/gems/nokogiri-* >/dev/null 2>&1 || gem $GI --force nokogiri -- --use-system-libraries
[ -d $M/gems/gems/pact_broker-2.122.0 ] || gem $GI puma pact_broker:2.122.0
[ -d $M/gems/gems/padrino-core-0.16.0.pre4 ] || gem $GI padrino-core -v 0.16.0.pre4
# As in ../linux/prepare.sh. No arm64 gem is published, but only its Ruby and an unused DLL are in it.
[ -d $M/gems/gems/ffi-1.17.4 ] || gem $GI ffi -v 1.17.4
[ -d $M/gems/gems/pact-ffi-0.5.8.1-x64-mingw-ucrt ] || gem install --no-document --install-dir $M/gems --ignore-dependencies --platform x64-mingw-ucrt pact-ffi -v 0.5.8.1
KOH_GEM="ruby $RB/bin/gem" sh $K/platform/hold-gems.sh $M/gems
L=$M/static-libs; mkdir -p $L
if [ ! -f $L/pact_ffi.lib ]; then
  F=pact_ffi-windows-aarch64.lib.gz; U=https://github.com/pact-foundation/pact-reference/releases/download/libpact_ffi-v0.5.8/$F
  ( cd $L && curl -fsSL -O $U && curl -fsSL -O $U.sha256 && sha256sum -c $F.sha256 && gunzip -c $F > pact_ffi.lib && rm $F $F.sha256 )
fi
cd $RB
ARCH=$(ruby -e 'print RbConfig::CONFIG["arch"]')
INC="-I$RB -I$RB/include -I$RB/.ext/include/$ARCH -I$W"  # not include/ruby: its io.h would shadow the CRT's
WRAPS=""
for f in CreateFileW CloseHandle GetFileType GetFileInformationByHandle GetFileInformationByHandleEx GetFinalPathNameByHandleW \
  DeviceIoControl GetFileAttributesW GetFileAttributesExW FindFirstFileW FindNextFileW FindClose GetFullPathNameW GetCurrentDirectoryW _wchdir _wopen _wfopen; do
  WRAPS="$WRAPS -Wl,--wrap=__imp_$f"
done
WRAPS="$WRAPS -Wl,--wrap=_wchdir -Wl,--wrap=_wopen"
# Without these the headers say dllimport, and lld won't pull such a symbol out of a static library.
STATIC_DEFS="-DLIBXML_STATIC -DLIBXSLT_STATIC -DLIBEXSLT_STATIC -DYAML_DECLARE_STATIC"
clang -O2 -Wall -c $HERE/vfs.c -o $W/vfs.o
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
  printf '%s\nextern void ruby_init_ext(const char *, void (*)(void));\nstatic void koh_register_static_exts(void){%s}\n' "$DECL" "$REG" > $W/static_exts.h
  clang -O2 $INC -c $W/extinit.c -o $W/extinit.o
  clang -O2 $INC -c $HERE/stub.c -o $W/stub.o
  DLOBJ=""; DLWRAP=""; DLLIBS=""; RENAMED=""
  if [ -f $app/koh.static ]; then
    $PACK dltable $W/$name.dltable.c $L llvm-nm < $app/koh.static
    tr -d "\r" < $W/$name.dltable.c.syms > $W/$name.syms
    clang -O2 -Wall -c $K/runtime/cdl.c -o $W/cdl.o
    clang -O2 -w -c $W/$name.dltable.c -o $W/$name.dltable.o
    clang -O2 -Wall -c $HERE/msvcshim.c -o $W/msvcshim.o
    DLOBJ="$W/cdl.o $W/msvcshim.o $W/$name.dltable.o"
    DLWRAP="-Wl,--wrap=__imp_LoadLibraryExA -Wl,--wrap=__imp_GetProcAddress -Wl,--wrap=__imp_FreeLibrary"
    # A library can bundle a dependency Ruby also defines. lld has no relocatable link to hide it with,
    # and llvm-objcopy rejects these MSVC archives, so whatever both define is renamed on Ruby's side.
    OURS="$ALLA $EXTA enc/libenc.a enc/libtrans.a enc/encinit.o $LIBRUBY"
    llvm-nm -gj --defined-only $OURS 2>/dev/null | sed "/^$/d" | LC_ALL=C sort -u > $W/$name.ours
    : > $W/$name.rename
    for l in $(awk "!/^#/ {print \$1}" $app/koh.static | tr -d "\r"); do
      llvm-nm -gj --defined-only $L/$l.lib 2>/dev/null | sed "/^$/d" | LC_ALL=C sort -u | LC_ALL=C comm -12 - $W/$name.ours | sed "s/.*/& koh_ruby_&/" >> $W/$name.rename
      DLLIBS="$DLLIBS $L/$l.lib"
    done
    echo "$(wc -l < $W/$name.rename) symbols renamed in Ruby"
    mkdir -p $W/rn; RENAMED=""
    for a in $OURS; do
      o=$W/rn/$(echo $a | tr /: __); llvm-objcopy --redefine-syms=$W/$name.rename $a $o; RENAMED="$RENAMED $o"
    done
    # An MSVC library asks for this by name. mingw-w64 calls the same aliases moldname.
    cp $(cygpath -m $MINGW_PREFIX/lib)/libmoldname.a $W/libOLDNAMES.a
    DLLIBS="-L$W $DLLIBS -lbcrypt -lntdll -luserenv -lsecur32 -lncrypt -lole32 -loleaut32 -liphlpapi -lshell32 -lpsapi -lpdh -lpowrprof -lnetapi32 -lsynchronization -lruntimeobject"
  fi
  $PACK pack --gems $M/gems --app $app --out $W/$name.db --skip-file $W/$name.skip $PACK_OPTS
  printf '.section .kohdb,"dr"\n.globl koh_db\n.globl koh_db_end\nkoh_db:\n.incbin "%s"\nkoh_db_end:\n' "$W/$name.db" > $W/db.S
  clang -c $W/db.S -o $W/db.o
  clang -O2 -static -fuse-ld=lld $WRAPS $DLWRAP -Wl,--gc-sections -s -o $M/out/$name.exe \
    $W/vfs.o $DLOBJ $W/extinit.o $W/stub.o $W/db.o ${RENAMED:-$ALLA $EXTA enc/libenc.a enc/libtrans.a enc/encinit.o $LIBRUBY} $GEMLIBS $DLLIBS \
    -lssl -lcrypto -lyaml -lz -lsqlite3 -lffi -lgmp -liconv -llzma $(ruby -e 'print RbConfig::CONFIG["LIBS"]') -lcrypt32 -lws2_32 -luser32 -ladvapi32 -lm
  ls -la $M/out/$name.exe; ldd $M/out/$name.exe
}
for a in ${APPS:-client broker pactffi}; do build_app $a; done
